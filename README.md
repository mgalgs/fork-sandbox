# fork-sandbox

*Sandboxed agents and orchestration framework*

**Skills:**

- `/fork-sandbox` - Runs an agent in a sandbox and gets a result back as a
  git branch and assets outbox. Multi-harness, multi-model. Includes a
  built-in review+fix loop (optional).
- `/sandbox-coder-mode` - For interactive orchestrator sessions where all
  implementation tasks are delegated to `/fork-sandbox` agents. See
  [Driving sandbox-coder-mode](#driving-sandbox-coder-mode).

Each `/fork-sandbox` run is one agent: a handoff goes in, a branch comes back. Agent
mail is the layer above that — a fleet of agents with standing
instructions and mailboxes, working asynchronously and talking to each
other by email. See [A fleet that emails itself](#a-fleet-that-emails-itself).
[lkml-review](https://github.com/mgalgs/lkml-review) is an example app built
on that toolkit: a patch series reviewed the way the Linux kernel mailing
list does it, by a panel of reviewer personas replying in threads while the
author posts v2, v3 and so on. The same store also carries mail between
your own interactive sessions; see
[Mail between your own sessions](#mail-between-your-own-sessions).

**Scripts (porcelain) for programmatic sandbox use:**

One entry point, `fork-sandbox`, with git-style verbs. Each verb routes to
the script that implements it, and every one of those scripts stays
installed and callable under its own name — `fork-sandbox status` and
`fork-sandbox-status.sh` are the same program.

- `fork-sandbox run <project-dir> <handoff-file>` — launch a run
  (`--harness`, `--review-loop`, `--refresh-at`, `--preset`, `--k8s`, ...)
- `fork-sandbox status <run-dir>` — watch it (`--result`, `--monitor`, `--monitor-terminal`)
- `fork-sandbox say <run-dir> <text>` — steer a running agent
- `fork-sandbox stop [--timeout SECS] <run-dir>` — abandon a local run,
  with a ledger trail
- `fork-sandbox prune [--dry-run] [--older-than DAYS]` — reclaim the
  clones of finished runs whose branch came home (also started at every
  launch; see [docs/prune.md](docs/prune.md))
- `fork-sandbox k8s submit|fetch --branch <name> ...` — start a cluster
  run from one machine, collect it from another
- `fork-sandbox log list|stats` — the run ledger: harness, model, tokens,
  cost, outcome
- `fork-sandbox configure` — install the per-machine config this host can
  discover
- `fork-sandbox validate-services <file>` — check the repo's services spec
  without a cluster
- `fork-sandbox mail send|reply|show|tree|list|inbox|seen ...` — the
  fleet's shared maildir-style message store
- `fork-sandbox fleet check|resolve|expand|roster` — the fleet's agent
  registry: personas, harness/model/network overrides, address lists
- `fork-sandbox postmaster deliver|status|flag|unflag` — the host-side
  router: wakes addressed agents, harvests replies, enforces stop rules
  (those three together are [agent mail](#a-fleet-that-emails-itself))

Usage examples for all of these: [Scripts](#scripts).

**Sandbox runtimes**

The above scripts and skills require a "sandbox runtime". This repo ships
support for:

- Linux (`bwrap`)
- macOS (containers — so actually just Linux)
- Kubernetes (NetworkPolicy egress, honoured by Calico, Cilium, kube-router
  and friends; details in [docs/kubernetes-runs.md](docs/kubernetes-runs.md))

**Agent harnesses**

Claude, Codex, and Pi are currently supported. Which harness runs is a
separate choice from what the sandbox may reach — see
[the three network modes](#the-three-network-modes).

- **Most secure:** `/fork-sandbox --harness pi --network sealed` under
  Linux. Runs without any network whatsoever, against your own LLM
  endpoint. External services (docker compose stack, other endpoints) can be
  individually mounted into the sandbox as unix sockets.
- **Frontier models:** `/fork-sandbox --harness claude`
- **Most scalable:** `/fork-sandbox --k8s` — each run is a Kubernetes Job.

**Pipelines as presets**

The whole multi-agent pipeline — who codes, who reviews, who maintains,
who fixes what each finds, with what loop caps — can be one named YAML
file instead of a fistful of flags:

```yaml
# ~/.config/fork-sandbox/presets/deep.yaml
agents:
  haiku-coder:
    harness: claude
    model: haiku
    repeat: 3           # every coding leg by this agent runs 3 passes
    refresh-at: 0.6
  reviewer:
    harness: pi
    model: moonshotai/kimi-k3
  coder:
    harness: claude
    model: fable
  elder:
    harness: claude
    model: opus

pipeline:
  - action: code
    agent: haiku-coder

  - action: review
    repeat: 3
    agent: reviewer
    fix_agent: haiku-coder   # findings re-run this agent, x3 (its repeat)

  - action: maintain
    repeat: 2
    agent: elder
    fix_agent: coder         # the maintainer's findings get the strong fixer
```

Then `fork-sandbox run --preset deep <project> <handoff>` runs it: a cheap
model types (and re-checks its own premature "done" — that is the
`repeat`), a cross-family reviewer reads the diff, and a maintainer with
a strong fixer has the last word. Explicit flags still override the
preset key by key. [docs/presets.md](docs/presets.md) has the format,
the precedence rules, and the sharp edges.

## The three network modes

Every run's implement leg is in exactly one of these, and the mode decides
what a compromised or misled agent can reach. A `--review-harness` that
differs from `--harness` runs its own leg in its own sandbox, which can land
in a different mode — see the Pro Recipe below, where a sealed implement leg
is paired with a pinned, credentialed review leg on purpose.

| Mode | Reaches | Use for |
|---|---|---|
| **Pinned** (default) | The internet, via your default interface only. Not the VPN, not the tailnet, not host loopback. | A Claude or OpenRouter run that needs to fetch packages and read docs. |
| **Sealed** (`--network sealed`) | Nothing. One OpenAI-compatible endpoint over a unix socket. | A model you host. Costs nothing, holds no credential, cannot exfiltrate — true of the implement leg; a networked `--review-harness` reopens all three for its own leg. |
| **Serviced** (repo opt-in; `--no-services` skips) | Whichever of the above, plus a per-run compose stack on unix sockets. | A suite that needs postgres or redis to run. |

Sealed mode is why a local model is worth the trouble. A local endpoint needs
no API key, so there is no credential in the sandbox to steal, and with no
network there is nowhere to send anything anyway. The implement leg costs
nothing, so a wrong answer wastes only time — naming a networked
`--review-harness` gives its own leg a credential, egress, and that harness's
price, same as any other run under it.

## Harnesses

| `--harness` | Runs | Credential in the sandbox |
|---|---|---|
| `claude` (default) | Claude Code | A short-lived access token |
| `pi` | [pi](https://github.com/earendil-works/pi) against OpenRouter, or against your own endpoint under `--network sealed` | Your OpenRouter key; **none** when sealed |
| `codex` | Codex CLI | Your ChatGPT auth |
| `agy` | Google's Antigravity CLI, running Gemini models (`hydrogen`, `neon`, `carbon`); local runs only | A Gemini API key in `agy.env` — never a Google login. See [docs/agy.md](docs/agy.md) |

**The harness is which agent binary runs; it is not what the sandbox may
reach.** That is `--network`, and the two are chosen independently — see
[the three network modes](#the-three-network-modes). `--network sealed`
requires a self-hosted endpoint, so it pairs with `pi`; `claude` and `codex`
talk to their vendors and are refused with it.

Every harness gets the same clone, the same provisioning, the same fetch-back,
and a review kit — two skills that let the run review its own work before it
reports back.

An operator can add skills of their own to every run, the same way: the agent
kit. Name them in `AGENT_KIT_SKILLS` in `~/.config/fork-sandbox/kit.env`
(spaces or commas between names), or per launch with `--kit-skill <name>`,
which is repeatable and adds to the machine list. Each name must be a
directory under `~/.claude/skills` that holds a `SKILL.md`; anything else
stops the launch before the clone is made. The skill is bound read-only into
every seat, and a `pi` leg is handed `--skill` for it. Keep a kit skill
self-contained. Scripts it calls must already be on the bound script toolbox,
and a symlink that points out of the skill directory dangles inside the
sandbox. `--kit-skill` is refused with `--k8s`, which ships no extra skills.

`pi` reads its per-machine config (an OpenRouter key, a model endpoint) from
`~/.config/fork-sandbox/`. `fork-sandbox configure`
discovers and installs it for you — see [docs/configure.md](docs/configure.md).

`claude`'s own credential can be pinned with `--claude-credentials <path>` or
`CLAUDE_CREDENTIALS` in `claude.env`, for one launch or one machine. When
neither is set and an operator has configured a pool of credentials plus a
headroom hook to pick between them, the launcher balances across the pool
instead of always defaulting to the same account — see
[docs/credential-balancing.md](docs/credential-balancing.md) for the pool,
the hook contract, and how the choice gets recorded.

## Pro Recipes

Recipe: Interactive orchestrator session using a frontier model
(claude+fable or codex+sol) with implementation delegated to a zero-cost,
self-hosted endpoint, but with 2 rounds of claude+opus (paid) review:

```
/sandbox-coder-mode --harness pi --network sealed --review-harness claude --review-model opus --review-loop 2
```

(you can ask your agent to save these as your machine-local defaults for
`/sandbox-coder-mode` so that in future sessions you just have to run
`/sandbox-coder-mode`)

---

Recipe: fan out implementation experiments

```
Implement alternatives B, C, and E in parallel with /fork-sandbox --k8s
```

---

Recipe: course-correct a run that is already going — delivered at the
agent's next tool call, with the same authority as the handoff:

```
fork-sandbox say <run-dir> "stop refactoring the tests; ship the fix first"
```

(in `/sandbox-coder-mode` you just say it — the session relays your words
into the running sandbox as an operator addendum)

---

Recipe: hand it a task too big for one context window. A run that fills
its window writes a handoff and forks a fresh session on the same clone
and branch — `--refresh-at`, on by default — so one launch chains
sessions until the work is done instead of degrading into compaction
(see [A run that refreshes itself](#a-run-that-refreshes-itself)):

```
/fork-sandbox implement the whole migration plan in PLAN.md, checking off items as you go
```

---

Recipe: adversarial review of a whole branch before a public push

```
Re-roll origin/main..HEAD into a reviewable patch series with the lkml-mode
toolchain (https://github.com/mgalgs/lkml-review) and run the panel on it.
I want the defect list before this goes public.
```

---

Recipe: a cold second opinion on an existing branch — one review leg, no
coding, no fix:

```
/fork-sandbox --review-only --checkout feature-x --review-base main
```

---

Recipe: find out whether the cheap model is actually cheaper

```
fork-sandbox log stats --by model,task.kind
```

## Install

> **Linux by default; macOS through a container.** The default isolation is
> bubblewrap plus a network namespace, which macOS has no equivalent for. A
> container backend implements the same contract and is the macOS path: build
> the sandbox image, set two environment variables, and the same commands work.
> Two macOS-specific properties are still unverified, and both fail closed —
> see [Portability](#portability).

```bash
git clone https://github.com/mgalgs/fork-sandbox ~/src/fork-sandbox
cd ~/src/fork-sandbox
./install.sh --check     # report what is missing
./install.sh             # symlink scripts onto PATH, skills into the farms
```

Everything installs as symlinks back into the checkout, so upgrading is
`git pull`. That is safe with runs in flight: a run executes a snapshot of
the scripts it was launched from (see "How a run works"), so the checkout can
move — a pull, a merge, a branch switch, even a move or delete — without
changing what any running run does.

A run clones whichever git repository you name, wherever it lives. (The old
`PROJECT_ROOTS` key in `projects.env` is no longer read.)

You need `bwrap`, `pasta`, `git` and `jq`. `tmux`, `socat`, `setsid`, `docker`
and `python3` each unlock a harness or a flag, and `--check` names which.

Read [docs/permissions.md](docs/permissions.md) before adding any allowlist
rules. A blanket approval is permanent, and the doc explains what each script
does and does not let a caller do.

## How a run works

```bash
fork-sandbox run ~/src/myproject /var/tmp/claude-scratch/handoff.md
```

That command clones the project, starts a headless agent inside a bubblewrap
sandbox with no access to your home directory, waits for it to finish, fetches
its branch back into your repo, and appends what it cost to a run log. You get
a run directory to watch and a branch to review. Your checkout is never
touched. In detail:

1. **Write a handoff.** A markdown file: the task, the constraints, what
   "done" means. It is the run's entire prompt — there is nobody to ask a
   follow-up.
2. **Launch it.** `fork-sandbox run <project> <handoff>`. It clones, provisions
   (`node_modules`, a venv, a service stack), and starts the agent detached.
3. **Watch, or don't.** `fork-sandbox status <run-dir>` prints the state,
   `--result` the final report, `--events N` the last N events, and
   `--monitor` a line-oriented feed an orchestrating agent can poll;
   `--monitor-terminal` is that feed reduced to the terminal event, for an
   orchestrating session that acts on terminal events only.
4. **Read the branch.** It is fetched back into your repo. Review it like a
   pull request from a stranger — a `Makefile` or a `package.json` script in
   it runs on *your* host the moment you build.

**A run executes a launch-time snapshot of its own scripts.** At launch, a
local run copies the whole `scripts/` directory of the checkout it was
launched from into `<run-dir>/scripts`, and everything the run executes from
then on comes from that copy, at every leg: what `run.sh` sources, the sandbox
wrapper and backend each leg is launched through, the formatter, the hooks
staged into the sandbox, `--refresh-at` continuations, re-running `run.sh` in
the run dir, and the run-log writer at the very end. The checkout's `pi-agent/` (the sandbox's
pi configuration, which `agent-sandboxed` finds beside the scripts it runs from)
is snapshotted to `<run-dir>/pi-agent` the same way. Inside the sandbox, the
`~/.claude/scripts` farm's links into that checkout resolve to the snapshot
too (it is bound read-only at the checkout's own path), so skills calling a
helper get the launch-time version; links into *other* checkouts stay live.
So the checkout is free to move while runs are in flight, and a run dir is
self-sufficient: deleting the checkout does not break a refresh continuation
or the run log. The operator commands you run from the host against a run dir
— `status`, `say`, `stop`, `log` — are not part of the run and use the live
checkout, with the run dir's file layout as their contract. (A `--k8s` pod run
receives its own, smaller set of scripts; see [docs/kubernetes-runs.md](docs/kubernetes-runs.md).)

Only committed work is fetched — a file the session edited but never
committed is never brought into step 4; it stays behind in the clone,
unreviewed. On a claude leg, a Stop hook already catches most of this
during the run itself, refusing to let an editing leg end its turn while
its clone holds uncommitted work or a background shell it started is still
running (see `docs/sandbox-quickstart.md`). The run also checks for this
itself right before it ends, regardless of harness: `git status
--porcelain`, run inside the sandbox rather than against the clone on the
host. A leftover file shows up as `uncommitted_files` (a count) and
`uncommitted_files_list` (up to 20 of the paths) in `summary.json`, and as
a `WARNING` naming them and the clone path in the printed summary and
`fork-sandbox status`, whether or not the run also committed something
else.

Pass `--review-loop 2` and the branch gets a quality pass before it comes back
in step 4: a fresh session reviews the commits the run just made and writes a
verdict, and if it found problems a third session fixes them and commits. That
repeats until the review approves, until a fix session stops making progress,
or until the count runs out. Each leg is a whole session at its selected
model's price, so reach for it when a defect would be expensive to find later — and
freely on a sealed run with no `--review-harness`, where the price is zero
either way. Naming a networked `--review-harness` turns that back into paid
sessions on whichever model it names, and reopens the network for that leg
even though the implement leg stays sealed.
The review verdict also carries the report shown first by `--result`; the
session's own account follows it.

Add `--review-model <model>` to run only the review legs on a different model.
Fix legs continue to use `--model`, keeping the original implementation model
responsible for applying the findings.

Pass `--maintainer-loop N` for the tier that decides whether the branch
lands: after the coding leg — and after `--review-loop`, when both are
given — a fresh session reviews the branch the way a maintainer judging a
pull request would, reading the surrounding code rather than the diff, and
on findings another fresh session commits the fixes; the pair repeats up
to N times, stopping on approval, the count, a fix session that commits
nothing, or a failed leg. Unlike the review loop it has no default model —
`--maintainer-model` is required (or the combined
`--maintainer-harness pi/<id>` form) — because the maintainer's verdict is
the run's last word on the branch, reported ahead of the review's. Its
`--maintainer-harness` takes the same `claude`/`pi`/`codex`/`agy`
choices as `--review-harness`, and a sealed implement leg with a
networked maintainer harness warns by name, as `--review-harness` does.
When the maintain step is the pipeline's last step and it approves, a
tidy-history leg runs right after it, on that same seat, and rewrites the
branch's commits into logical ones — see "The tidy leg" in `fork-sandbox.sh`
for the contract it runs under. A pipeline whose maintain step runs
earlier, or that has none, is left for whoever integrates the branch to
reshape by hand.

Use `--review-only --checkout <ref>` to review an existing branch after the
fact. It runs one review leg and returns no coding or fix changes; use
`--review-base <ref>` to choose the start of the reviewed range. This also
supports comparing two reviewers on the same branch. The handoff you pass is
embedded in the review leg's prompt as the review brief for this run, not as
the branch's spec, since this run never had the spec the branch was built
against.

The launcher accepts either `--model sol --harness codex` or the pasteable
combined form `--harness codex/sol`. It resolves personal aliases from
`~/.config/fork-sandbox/aliases.conf` first, then Codex aliases against the
models its local cache actually offers. Use `--dry-run` to print the resolved
harness and model without creating a run, or `--model-unchecked` to send a new
model id verbatim before it appears in the cache.

## A run that refreshes itself

An interactive session that fills its context window writes a hand-off and
forks a fresh session rather than degrade into compaction. `--refresh-at`
gives an unattended run the same move, with no human in the loop.

Its default is on: `--refresh-at 0.5` nudges a session, once, when it has used
half its model's context window, to finish the step it is on, commit, write a
self-contained hand-off to a writable outbox, and end its turn. If it does,
the run moves that hand-off to `<run-dir>/handoff-N.md` — the record — and
starts a fresh session on the *same clone and branch* with it as the prompt:
continuation N, with no memory of the session before it. Every continuation
also gets the original hand-off this run was launched with, embedded
verbatim ahead of the previous leg's own, so a long chain never loses track
of the task itself. That repeats, on the same nudge-and-check cycle, until a
leg ends with nothing waiting in the outbox — the ordinary ending — until
`--refresh-max` legs have run (default 6), or until a nudged leg ends its
turn without writing a hand-off at all. `--review-loop`, when both are given,
then runs once, after the *last* coding leg, over every commit the whole
chain made.

A session can keep working and committing for a long time after writing its
hand-off without ever rewriting it, which would start the next leg from a
document that no longer describes reality. If a hand-off already sitting in
the outbox predates the clone's last commit by the time that leg tries to
end its turn, it is sent back once to rewrite it; if the leg ends anyway
(crash, timeout), the continuation it forks is warned in its own prompt
instead.

```bash
fork-sandbox run --branch "<branch>" "<path>" "<handoff>"                # on by default
fork-sandbox run --refresh-at 0 --branch "<branch>" "<path>" "<handoff>" # disabled
fork-sandbox run --refresh-at 100000 --refresh-max 3 \
    --branch "<branch>" "<path>" "<handoff>"                           # an absolute token count
```

It costs what it looks like it costs: each continuation is another whole
session, at the same model's price. `<run-dir>/summary.json`'s
`continuations` array and `refresh` field say what happened — how many legs
ran, each one's exit, cost and usage, and how the chain ended — and
`total_cost_usd` folds every continuation in beside the review loop's own
legs, the same way it already does for `--review-loop`.

This applies to every code and fix leg, not only the run's first one: a
pipeline's code step at any position, each pass of a repeated code step,
and the fix leg of a review or maintain loop each get their own chain,
sized against that leg's own model, capped by `--refresh-max`
independently. Those other chains land in `summary.json`'s `leg_refreshes`
array instead of `continuations` — one entry per leg that was eligible to
refresh, naming its leg, kind, how its own chain ended and its own
continuations — so `refresh`/`continuations` keep meaning exactly the
run's first (step-1 implement) leg, as they always have. A fix leg's own
continuation carries what that leg was asked to fix (the findings it was
given), not just the run's original brief. Plan, review and maintain legs
never refresh — they are short read-and-verdict legs.

A claude leg (implement, continuation, review, fix or maintainer alike)
that fails on an auth or transient provider error — a revoked OAuth token,
an overloaded model — is retried, fresh, up to twice before the run gives
up on it. `summary.json`'s `leg_retries` totals every retry the whole run
made; a continuation's own retries also show up in its `continuations`
entry, and a review/fix/maintainer iteration's in its own loop record —
see `docs/presets.md`'s "Composed runs" section for the exact shape.

**`claude` only, for now.** The threshold is measured by a hook installed into
the local sandbox's claude session, which reads the transcript on every tool
call; `pi` and `codex` have no hook system to measure with, so
`--refresh-at` is refused outright on those harnesses.

**On `--k8s`** the pod runs the same loop, from the same shared code and with
the same default (`--refresh-at`/`--refresh-max` are accepted and behave as
above). Two things differ: the pod never measures cost, so a continuation
entry in `summary.json` carries its leg, exit and hand-off but no cost or
usage; and the pod's records (`handoff-N.md`, `continuation-prompt-N.md`,
`events-continuation-N.jsonl`, `refresh.json`) are pulled back as run
evidence instead of landing in a local run directory.

## Driving sandbox-coder-mode

Stay in *idea space*: the orchestrator session is where you think — goals,
constraints, verdicts on what comes back. The moment you catch yourself
dictating edits, hand the thought to the mode instead and let a run do the
typing.

Start it, speak in goals, end it with a sentence:

```
/sandbox-coder-mode

fix the flaky tests
...
exit sandbox coder mode
```

What to expect while it is on:

- Coding work dispatches by its shape, not its origin: a build becomes a
  sandboxed run on an `sbx-` branch, while a small, self-contained edit —
  right by reading, a few lines across a file or two — executes
  in-session. The session reports each sandboxed round in a few lines —
  branch, what landed, whether the suites pass on the host, any caveat —
  and quotes the cost every round.
- The session sizes each round and builds its pipeline up from a floor of
  one code leg plus its own read of the diff. It adds a review leg when
  existing behaviour changes or the code is security-sensitive, and a plan
  stage, second seat or maintainer only for large, cross-subsystem or
  shared-default-path work. Harness and model follow whatever quota
  information the environment exposes. `~/.config/fork-sandbox/coder-mode.env`
  sets which seats it may use and, optionally, a ceiling. Every routing
  decision is announced with its size estimate, time estimate, reason and
  the cheaper option it passed over.
- To pin one composition for a whole session, name it on the invocation:
  `/sandbox-coder-mode --preset <name>` (a file in
  `~/.config/fork-sandbox/presets/`) or `--pipeline <spec>` runs every
  round on it and turns routing off. A composition you name for a single
  round always wins.
- Steer a round in flight by just saying so — the session relays the
  correction into the running sandbox as an operator addendum, without
  restarting it.
- Nothing is pushed until you say "push". Integrated-but-unpushed work
  accumulates on your working branch, and the session names the count.
- Built for long horizons: commit contracts per round, handoffs between
  context windows, and distrust of a run's own self-report are the default
  discipline, not a flag. (`--long` is still accepted; it changes nothing.)

## Driving fork-sandbox from another program

A client that keeps one long-lived agent conversation per unit of work —
one state dir, one draft branch, many notes submitted over time — drives
fork-sandbox with `--resume` instead of a bare `run`:

```
fork-sandbox run --resume <state-dir> [--base <draft>] [extra args...] <project> <note.md>
```

`<state-dir>` is a directory under the scratch root, the same place a
`--session-state` directory lives (fork-sandbox creates it on first use).
It submits, prints exactly the run directory on stdout, and returns —
well under 60 seconds, detaching on `--k8s` rather than blocking for the
run's whole length; a local run already detaches via tmux on its own.
Submitting the same `<note.md>` path again prints the same run directory
and starts nothing new — safe to retry after a crash. A second, different
note submitted while the first is still active is refused outright,
never raced against the first run's session store: one state dir runs
one agent at a time.

**The branch.** The first submit in a fresh state dir starts a new
conversation on a fresh branch off the project's main branch (no
`--base`). Hand that branch back as `--base <draft>` on every later
submit into the same state dir, and each run starts from the draft's own
tip, continues the same agent conversation (the previous run's session is
discovered and resumed automatically), and fetches back into the *same*
branch name, fast-forward only — a non-fast-forward (the branch moved
elsewhere while the run was in flight) fails that run and leaves the old
tip untouched. fork-sandbox never mints a second branch for a state dir
on its own; if continuing one branch is ever blocked by something real,
the run fails rather than silently forking a new name.

**Polling.** `fork-sandbox status --json <run-dir>` carries at least
`state` (`queued` | `working` | `replied` | `failed`, plus `orphaned` --
see below -- for a `--k8s` run specifically), `branch` (fetched into the
project repo before `state` becomes `replied`), and `reply_file`
(`<run-dir>/outbox/reply.md` — the agent's own reply when it wrote one,
otherwise the rendered session result, readable once `state` is
`replied`). Every key `status --json` already had stays exactly as it
was; these are additive, and present whether or not the run was started
by hand or through `--resume`.

A `--k8s` run's own host-side driver can die while its pod keeps working
(a host restart, an evicted client). `state` then reads `orphaned`
instead of `failed` as long as the pod is still alive, and `failed`
(unchanged) with an added `reason` key once there is truly nothing left
to recover (the pod already exited or is gone). `fork-sandbox adopt
<run-dir>` re-adopts an orphaned run from exactly where its driver left
off; see "Re-adopting a run whose host-side driver died" in
docs/kubernetes-runs.md.

The fetch-back into the project repo is not forced, and git refuses to
update a branch that is checked out in that repo or any of its
worktrees. Keep the draft branch checked out nowhere while a run is in
flight; read it with `git show` or a detached checkout.

**What `--resume` owns vs. what it refuses.** It computes
`--session-state`, `--resume-session` and the branch's starting point
itself, so those flags (and `--branch`, `--session-id`, `--clone-dir`)
are refused alongside it — pass `--base` instead to choose the branch.
Everything else (`--harness`, `--model`, `--k8s`, `--timeout`, ...) is
forwarded through untouched. Scope: the default single-leg pipeline,
local or `--k8s` — a composed preset or review loop is not refused, but
is not what this was built or tested against.

fork-sandbox's own bookkeeping for a state dir lives under
`<state-dir>/.fork-sandbox/`; it never reads or writes
`<state-dir>/session.json`, which belongs to the client.

## A fleet that emails itself

You mail an agent. It wakes up in a sandbox, reads the thread, does
something, and replies. Its reply is mail too, so it can wake somebody
else. The conversation is the program.

```bash
fork-sandbox fleet check                    # who the agents are
fork-sandbox postmaster deliver --project ~/src/proj &
fork-sandbox mail send --from @operator --to @reviewer --cc @crew \
    --subject "look at the parser rewrite" --body ./ask.md
```

The shape of it:

- **An agent is a (persona, mailbox) pair** — a markdown file of standing
  instructions and an `@name`. Nothing runs between wakes.
- **`To:` wakes an agent, and `Cc:` does too, by default.** A Cc'd agent
  is told a reply is optional and expected only when something genuinely
  matters; a seat that should never speak unprompted sets
  `wake-on-cc: false`, which is what makes a mostly-watching maintainer
  seat free.
- **The thread is the memory.** Every wake carries the whole thread, so
  session resume (claude seats) is a cost optimization, never a
  correctness requirement.
- **Privacy is addressing, not access control.** A private conversation
  is a thread whose recipients are its participants; a wake's world is
  the thread it was woken for.
- **Stop rules from day one** — an `X-Hops` counter, a per-thread spawn
  budget, and a Cc-only wake replying only when something genuinely
  matters — so a conversation cannot run away. The operator re-arms a
  stalled thread just by mailing into it.
- **Real email is the model**, down to `> ` quoting that nests to `> > `.
  That is also the security boundary: header and separator lines are the
  only unquoted lines the renderer emits, so no message body can forge a
  message from someone else.

Seats are per agent, so one fleet can mix a claude reviewer, a sealed pi
worker and a codex second opinion on the same thread.
[docs/agent-mail.md](docs/agent-mail.md) has the store format, the
routing rules, the registry schema and the limits.

## Mail between your own sessions

The same store also carries mail between your interactive sessions. Run a
few Claude Code sessions side by side — one on the frontend, one on the
API, one on the docs — and each takes a lane: a mailbox named for the work,
not the session. Mail sent to `@frontend` waits for whichever session
holds that lane. So a session can hand off to a fresh one and the mail
still arrives.

```bash
lane-mail.sh register frontend --about "the web app, not the API"
lane-mail.sh send --from @frontend --to @api --subject "new field?" --body -
lane-mail-watch.sh frontend --wait     # background command; exits when mail lands
lane-mail.sh lanes                     # who is out there, live or stale
```

- **No postmaster.** Nothing is spawned. Hooks show a session its unread
  mail between turns. To wake an idle session, its own watcher has to be
  running.
- **A separate root** (`/var/tmp/claude-scratch/lane-mail`), so lane names
  never show up as unknown agents in a fleet's panels.
- **Liveness.** `lanes` marks a lane `live` while the Claude Code process
  that registered it is still running, and `stale` once it is gone. `send`
  warns when a lane has no live session, and delivers anyway.
- **Other hosts.** `@lane:host` delivers over ssh to a peer listed in
  `~/.config/fork-sandbox/lane-mail-peers`. The far side's key is pinned
  to a delivery-only command.
- **Typing `@` in the prompt** opens a lane picker (`mods/lane-complete`).
  The `lane-mail-register` skill takes a lane for a session.

[docs/agent-mail.md#lane-mail](docs/agent-mail.md#lane-mail) has the
details.

## Scripts

The porcelain, for when there is no agent in the loop. `fork-sandbox` is a
git-style dispatcher: it routes a verb to the script that implements it and
gets out of the way, so `fork-sandbox status --result <run-dir>` and
`fork-sandbox-status.sh --result <run-dir>` are the same command. Both
spellings work — the verbs keep one name on your PATH instead of seven. Each
prints its full doc with `--help`, and a `--help` after a verb reaches the
underlying script. Everything not listed here — `fork-sandbox-lib.sh`, the
pod-side k8s scripts, `sandbox-backend-*` — is plumbing, reached through the
calling script's own directory rather than by typing its name.

The examples below are the ones worth showing, not the list that decides
what lands on your PATH. `install.sh` decides that, in its `PORCELAIN` and
`PLUMBING` arrays, and it draws the line by a stricter test: porcelain means
something has to find this **without** a `script_dir` to search from — a
hook that invokes it by bare name, or another script with its installed path
hardcoded. That catches names nobody ever types, which is why
`claude-sandboxed` is porcelain: `fs_require_sandbox_wrapper` takes it from PATH
when it is there, falls back to its hardcoded install path when it is not,
and refuses to start a run only when neither exists. Classify a new script
in `install.sh`, not here.

```bash
# Launch a run, get a branch back — the engine under /fork-sandbox and
# /sandbox-coder-mode
fork-sandbox run ~/src/proj /var/tmp/claude-scratch/handoff.md
fork-sandbox run --review-loop 2 --review-model opus ~/src/proj handoff.md
fork-sandbox run --harness pi --network sealed ~/src/proj handoff.md   # your model, no network
fork-sandbox run --preset deep ~/src/proj handoff.md        # a named pipeline (docs/presets.md)
fork-sandbox run --wait ~/src/proj handoff.md                # block here until it ends
fork-sandbox run --wait --wait-timeout 1800 ~/src/proj handoff.md  # give up after 30m

# Watch it
fork-sandbox status <run-dir>              # status at a glance
fork-sandbox status --result <run-dir>     # the final report
fork-sandbox status --monitor <run-dir>    # line feed for an orchestrating agent
fork-sandbox status --monitor-terminal <run-dir>  # the arm the skills use: the terminal event only

# Watch a fleet of them
fork-sandbox status --json <run-dir> <run-dir>...   # {"runs": [...], "totals": {...}}
fork-sandbox status --json --set <run-dir>          # same wrapper shape, forced for one seat

# Steer it while it runs — delivered at the session's next tool call
fork-sandbox say <run-dir> "stop refactoring the tests; ship the fix first"

# Abandon it. TERM to the runner, wait up to --timeout (default 60s) for
# its own teardown to fetch the branch back and record why it ended, then
# fall back to doing that host-side if it does not respond in time.
fork-sandbox stop <run-dir>
fork-sandbox stop --timeout 120 <run-dir>

# Run in a cluster: submit from anywhere, collect from anywhere
# (fork-sandbox run --k8s is the one-shot submit+wait+fetch form)
fork-sandbox k8s submit --branch sbx-fix --model sonnet ~/src/proj handoff.md
fork-sandbox k8s fetch --branch sbx-fix ~/src/proj

# Per-machine config this host can discover — endpoints, keys, cluster
fork-sandbox configure

# The run ledger: every run appends harness, model, tokens, cost, commits
fork-sandbox log list --days 14
fork-sandbox log stats --by model,task.kind

# The same sandbox, interactively — you at the keyboard
claude-sandboxed ~/src/proj
```

`fork-sandbox stop` is local-run only — a `--k8s` run is refused, with a
message pointing at `fork-sandbox-k8s.sh rm` instead. It records why the
run ended, distinguishing three cases in `fork-sandbox status`'s state
line: `stopped` (the runner got the signal and tore itself down normally),
`stop-timeout` (it did not respond within `--timeout`, so the verb
completed the run itself — fetch, branch cleanup, exit code, ledger
record — the same way a crash recovery would), and `salvaged` (the runner
was already dead when the verb ran, e.g. after a raw `tmux kill-session`,
so it went straight to that same host-side completion). Run against an
already-ended run, it is a no-op.

`fork-sandbox status --json` with one run dir is unchanged: the run's
summary object, hard-exiting 1 until `summary.json` exists. Point it at
two or more run dirs, or add `--set` (which forces the wrapper shape even
for a single dir -- useful when a caller does not know in advance how many
seats it is watching), and it switches to a fleet view,
`{"runs": [...], "totals": {...}}`, one entry per argument in argument
order. A run still in flight, or dead before its summary was fetched,
never fails the whole call -- it gets a smaller entry built from what is
on disk instead, marked `"summary": false` so a consumer can tell it
apart from a real summary at a glance. A member that does have a
summary but whose `exit_code` in it is `null` (some harnesses write
that when they could not read the exit code at all) is derived as
`"unknown"`, not guessed as `"done"` or `"failed"` -- the same rule
`totals.cost_usd_total` follows below, applied to state instead of
cost. `totals` holds `runs` (the count
of entries in the fleet), `states` (a count per state, keys present
only for states that actually occur in this set -- not a fixed list),
and the same care applied to cost: `cost_usd_total` only sums runs
whose cost is a real number, `runs_with_cost` and `runs_without_cost`
split the set the same way, an unknown cost (missing or null) is
counted in `runs_without_cost` and never folded in as a `$0`, and
`cost_usd_total` itself is `null`, not `0`, when nothing in the set is
known. Note that `totals` deliberately mixes two defaulting rules: an
absent `states` key is a genuine zero (no member is in that state),
while a null `cost_usd_total` means NOT KNOWN — so a uniform
`x or 0` / `.get(key, 0)` accessor written across the whole object
gets every count right and the cost silently wrong, reporting a fleet
of unknown-cost runs as $0 spent. Default the counts, never the cost.

`fork-sandbox run --wait` turns the ordinary detached launch into a
synchronous one: after printing the same launch block an unwaited `run`
prints, it streams `fork-sandbox-status.sh --monitor-terminal <run-dir>`
and blocks until the run reaches a terminal state, then exits with the
run's own outcome instead of `status.sh`'s own always-0 exit:

| `--wait` exit | meaning |
| --- | --- |
| `0` | the run's own exit code was `0` |
| `1`-`255` | the run's own exit code, unchanged |
| `124` | `--wait-timeout` expired; the run is still going, untouched |
| `125` | the outcome is unknowable: no exit-code file was ever written (run dir gone, runner abandoned, or it never started), or the watcher itself failed before certifying a terminal state — the printed line says which |

A run whose own exit code happens to be `124` or `125` is
indistinguishable from a timeout or an unknowable outcome on the exit
code alone — the same compromise GNU `timeout` makes; the lines `--wait`
prints disambiguate. And the exit code is the *run's* outcome, not the
branch's: a run that exits `0` having committed nothing, or whose branch
fetch failed, still yields `0` — when the branch itself is what you
need, check `fetched` in the printed summary (or `summary.json`).

`--wait-timeout <secs>` wraps the watch in `timeout --foreground <secs>`;
on expiry it does not stop, signal, or clean up the run — that is a
decision for the caller, via `fork-sandbox stop <run-dir>` or by re-arming
`fork-sandbox-status.sh --monitor-terminal <run-dir>` to keep waiting.
`--wait-timeout` without `--wait` is refused, as is `--wait` together with
`--k8s` (v1 waits on local runs only) or `--foreground` (which already
blocks).

## Why

There are two usual ways to run a coding agent. Approve every action by hand,
which is slow and turns into rubber-stamping after the twentieth prompt. Or
turn approvals off and let it work in your checkout, where a mistake — or a
prompt injection in something it read — lands in your real repo, with your ssh
keys, your dotfiles and your VPN in reach.

fork-sandbox does neither. The agent works in a disposable clone, inside a
sandbox that contains no `~/.ssh`, no `~/.aws`, no dotfiles, and no route to
your VPN or tailnet. The only thing that comes out is a git branch, fetched
back into your repo when the run ends.

What you get:

- **Nothing to babysit.** Headless: no keypress, no attached terminal. It
  exits on its own and writes down what happened.
- **Containment.** The sandbox sees the clone, the host toolchain, and nothing
  else of yours. Egress goes out your default interface only, so a VPN or
  tailnet the host can reach, the sandbox cannot. Or seal the network
  entirely.
- **Free runs against your own model.** Point it at a model you host and the
  sandbox gets *no network at all* — the endpoint arrives over a unix socket.
  The tokens are yours, no credential is inside, and there is nowhere to
  exfiltrate to. An endpoint behind an ingress works too: use the hostname
  its router expects, which the sealed sandbox maps only to its loopback
  bridge so the HTTP Host header remains correct. That is the implement leg;
  a networked `--review-harness`
  gives its own leg a credential, egress, and a price, on purpose.
- **Steering without attaching.** `fork-sandbox say` sends a running
  session an addendum, delivered at its next tool call.
- **A record.** Every run appends harness, model, tokens, cost and commits to
  a log you can query later — which is how you find out whether the cheap
  model was actually cheaper.

## Portability

The scripts above the sandbox are ordinary bash. The sandbox itself is
bubblewrap, pasta and network namespaces, all Linux-specific. That layer is a
**backend interface**: one executable per isolation mechanism, behind a fixed
contract, chosen with `FORK_SANDBOX_BACKEND`. Two implementations exist —
`sandbox-backend-bwrap`, the default, and `sandbox-backend-container` — and
`claude-sandboxed` and `agent-sandboxed` are their callers. The contract is
written down in [docs/sandbox-backend.md](docs/sandbox-backend.md).

Kubernetes is deliberately **not** a third backend. In a cluster the pod is
already the sandbox, and the contract's host-path options do not survive the
trip to another node — so the whole *run* moves there instead of one command:
`fork-sandbox run --k8s` submits it as a Job, running pi against a shared
model proxy or Claude Code against a per-run proxy, the pod itself holding
no credential either way. [docs/kubernetes-runs.md](docs/kubernetes-runs.md)
is the full design.

macOS's own `sandbox-exec` is not a substitute: its network control is
allow-all-or-nothing, so pinned egress and the sealed bridge cannot be
expressed with it. Running the sandbox in a Linux container is the realistic
path, which is what `sandbox-backend-container` is for: there the runtime's
Linux VM supplies the kernel, so the port becomes a second backend rather than
a translation.

### Running it on macOS

```bash
brew install bash coreutils util-linux   # util-linux is keg-only: add its bin to PATH
./install.sh --check                     # says what is still missing
./scripts/build-sandbox-image.sh         # the userland the sandbox runs
export FORK_SANDBOX_BACKEND=container
export FORK_SANDBOX_CONTAINER_IMAGE=fork-sandbox:latest
```

From there the commands are the same as on Linux.

The image is the part worth understanding. bwrap mounts the host's `/usr`, so
a bwrap sandbox borrows the host's tools; a container's userland is its
image's. So the agent CLIs, node and git live in the image rather than being
bound in from the host — which is what makes a Mac possible at all, since a
Mach-O binary cannot execute in a Linux container. The callers ask the backend
which case they are in (`--capabilities`, in the contract) rather than testing
`uname`, because a *Linux* host running the container backend has the same
problem: the image's `/usr` is not the host's either.

That image holds the agent CLIs and a run hands them your access token, so it
is a supply-chain surface. There is no registry copy; you build it from
[images/sandbox/Dockerfile](images/sandbox/Dockerfile), and a repo needing more
than the base should build its own image `FROM` it.

### What is still unverified on macOS

Three things have never executed on a Mac. The first two fail closed, so the
consequence there is a refused run rather than a sandbox that quietly holds
less than it claims:

- **The Darwin routing branch**, which builds pinned egress.
  `tests/sandbox-backend-container-test.sh` drives it on any host with stubbed
  Darwin commands, but the fixture is representative rather than captured.
  Replacing those stubs with real `netstat -rn -f inet` and `ifconfig` output
  from a Mac is the one step that settles it, and the cheapest useful thing a
  Mac owner can contribute.
- **Unix-socket bridges**, and so `--network sealed`, which is a sealed
  sandbox plus a bridge. Docker Desktop and Colima share files over virtiofs
  or a FUSE gateway, and unix sockets generally do not survive that.
- **Per-run services.** These are opt-*out*, so a repo carrying a
  `sandbox-services.sh` hook gets them on a Mac whether or not anyone planned
  for it. Whether the sockets they publish survive Docker Desktop's filesystem
  sharing is the same open question as the bridges. `--no-services` turns them
  off.

[docs/macos-support.md](docs/macos-support.md) has the full design and the
remaining checklist.

## What this does not protect you from

Namespace isolation is not a virtual machine. There is no seccomp filter, and
a kernel bug still breaks out. A non-sealed run reaches your LAN as *this
machine* — pasta re-originates its connections from the host address, so
anything on your network that trusts IP rather than a credential trusts the
sandbox too. And the sandbox contains the session only while it runs; it does
not make the code it wrote safe. That is what the review is for.

[docs/claude-sandboxed.md](docs/claude-sandboxed.md) has the full account:
what is mounted, what is not, and a numbered list of the gaps.

## Documentation

- [docs/sandbox-quickstart.md](docs/sandbox-quickstart.md) — start here; the
  levels, from a plain run to a sealed one with services.
- [docs/configure.md](docs/configure.md) — `fork-sandbox configure`:
  discover and install the per-machine config above, and how to add a
  discoverer of your own.
- [docs/claude-sandboxed.md](docs/claude-sandboxed.md) — the sandbox itself.
- [docs/presets.md](docs/presets.md) — agents and a pipeline in a named
  file (`--preset deep`) instead of a fistful of flags.
- [docs/agent-mail.md](docs/agent-mail.md) — a fleet of agents that work
  asynchronously and talk to each other by email: the store, the
  registry, the router, and the stop rules.
- [docs/sandbox-services.md](docs/sandbox-services.md) — the committed
  contract a repo uses to declare its service stack.
- [docs/permissions.md](docs/permissions.md) — running these without a prompt.
- [docs/prune.md](docs/prune.md) — `fork-sandbox prune`: which finished
  runs' clones are reclaimed, what stays, and the retention key.
- [docs/sandbox-backend.md](docs/sandbox-backend.md) — the isolation contract
  and its two implementations.
- [docs/kubernetes-runs.md](docs/kubernetes-runs.md) — running a whole run in a
  cluster, and why that is not a backend.
- [docs/k8s-platform.md](docs/k8s-platform.md) — teaching the cluster path
  about your platform, with a `fork-sandbox-k8s-platform-<name>` plugin.
- [docs/prompt-overlays.md](docs/prompt-overlays.md) — overriding what a run
  is told, from `~/.config/fork-sandbox/prompts/`.
- [docs/credential-balancing.md](docs/credential-balancing.md) — picking a
  Claude credential from an operator-configured pool instead of always
  defaulting to the same account.
- [docs/account-profiles.md](docs/account-profiles.md) — routing a run's
  Claude and codex logins by who launched it, when one machine serves more
  than one billing owner.
- [docs/sandbox-backend-container.md](docs/sandbox-backend-container.md) — the
  container backend: mechanism, threat model, and limits.

Every script also documents itself: run it with `--help`, or read the header
comment, which is the same text.

## License

MIT — see [LICENSE](LICENSE).
