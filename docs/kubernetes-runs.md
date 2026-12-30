# Running a sandboxed agent in Kubernetes

**Status: v1 built.** `scripts/fork-sandbox-k8s.sh` is the client,
`manifests/k8s/` is the bundle it applies, and
[docs/k8s-platform.md](k8s-platform.md) is the pluggable layer underneath it,
implemented once by `fork-sandbox-k8s-platform-generic`. Several decisions
below changed after this document was first written and before anything was
built; each says so where it applies, because the reasoning that led to the
change is worth keeping even after the design itself moved on.

This follows the pattern `docs/sandbox-backend-container.md` set — the design
is written down and agreed before implementation, because the parts that have
to be right are cheaper to get right on paper. It is a companion to
[docs/k8s-platform.md](k8s-platform.md), which is the contract for the one
part of this that varies by cluster: this document is the shape of a run,
that one is the interface a specific cluster's CNI dialect implements.

Running the agent-mail postmaster itself as a cluster Deployment, rather
than on a laptop, is a separate piece built on top of this one; see
[docs/cluster-postmaster.md](cluster-postmaster.md).

The goal is a self-hosted cloud agent: submit a task from anywhere with cluster
access, and a few minutes later fetch a branch. Anyone who can reach the cluster
gets an agent, which is what makes it usable from CI rather than only from a
workstation.

```
scripts/fork-sandbox-k8s.sh install
scripts/fork-sandbox-k8s.sh submit --branch my-branch --model moonshotai/kimi-k3 \
    ~/src/myproject ~/handoff.md
scripts/fork-sandbox-k8s.sh fetch --branch my-branch ~/src/myproject
```

Or, to block on the whole thing in one call — the cluster analogue of a local
`fork-sandbox.sh` launch:

```
scripts/fork-sandbox-k8s.sh run --branch my-branch --model moonshotai/kimi-k3 \
    ~/src/myproject ~/handoff.md
```

Or, for a fan-out, the phases on their own — submit every run up front,
wait on them, collect them:

```
scripts/fork-sandbox-k8s.sh submit --branch my-branch-a --model moonshotai/kimi-k3 \
    ~/src/myproject ~/handoff-a.md
scripts/fork-sandbox-k8s.sh submit --branch my-branch-b --model moonshotai/kimi-k3 \
    ~/src/myproject ~/handoff-b.md
rc_a=$(scripts/fork-sandbox-k8s.sh wait --branch my-branch-a)
rc_b=$(scripts/fork-sandbox-k8s.sh wait --branch my-branch-b)
scripts/fork-sandbox-k8s.sh collect --branch my-branch-a ~/src/myproject
scripts/fork-sandbox-k8s.sh collect --branch my-branch-b ~/src/myproject
```

`run` is `submit` + `wait` + `collect`, literally: the second and third
phases are their own verbs (below) and `run` composes them. It exists so a
caller never has to hand-roll the polling loop in between `submit` and
`fetch` themselves. `submit`/`fetch` stay available on their own for the
case they were built for: starting a run from one place — a workstation
before walking away, a CI job that should not block — and collecting it
later from somewhere else, on nobody's clock but the operator's.

The wait is a poll for a sentinel the pod's entrypoint writes right after
the agent exits, `/work/.run-complete`, whose contents are the agent's own
exit code (see `fork-sandbox-k8s-entrypoint.sh`). It cannot be a wait on pod
phase instead: the pod deliberately stays `Running` for up to `K8S_RUN_TTL`
after the agent finishes, idling so its clone survives long enough to be
fetched (see "v1: the pod idles after the agent exits" below) — so `Running`
means anything from "the agent is still working" to "the agent finished
five minutes ago and is waiting to be collected," and only the sentinel
tells the two apart. `run` polls every 10 seconds (each probe is a `kubectl
exec`), gives up after `--timeout` (default 3600, matching the entrypoint's
own `RUN_TTL` default — waiting longer than the pod will idle for is
pointless — but that is a legacy single-leg run's default; a composed run,
submitted via `run --run-dir DIR`, instead defaults to 3600 seconds times
the MAXIMUM number of legs the runner can start for `DIR/pipeline.json`,
summed over every step: a code step's `repeat` cap, each pass counted
once; a review or maintain step's `repeat` cap, each iteration counted as
`1 + fix.repeat` legs (its own leg, plus a fix leg for each of
`fix.repeat`'s passes) — `fix.repeat` defaulting to 1 even when the step
has no `fix` key at all, since the runner still resolves a fix seat for a
FINDINGS verdict either way; and, on top of every code
pass and fix leg whose harness is `claude` with refresh enabled (the
default for a claude leg — see "A claude pod refreshes its own context"
below), up to `--refresh-max` (default 6) further continuation legs. A fix
seat with no harness of its own inherits `--harness`'s, the same fallback
the runner itself applies. `--timeout` overrides either default), and
detects a pod that died before
writing the sentinel — an OOM kill, a crashed image pull, a node eviction —
by checking pod and Job state each iteration, rather than polling a corpse
for the full timeout. A run still going at the deadline is left exactly as
it is: `run` does not fetch a half-finished branch and does not remove a
still-running pod, and
its error message prints the exact `fetch` command to run by hand once the
agent does finish. The cluster is the backstop for a driver that is
gone: submit records the run's `TIMEOUT` (the resolved `--timeout`, 3600
for a bare `submit`) and gives the Job `activeDeadlineSeconds` = `TIMEOUT`
+ 600, so a Job nobody is left to wait on is stopped rather than running
until something removes it. The 600 seconds leave the driver's own timeout
to fire first. `--timeout 0` sets no deadline. `--keep` skips the final `rm`, for a caller who wants
the Job and pod left in place after a successful fetch. `run` and `collect`
also pull the run's **evidence** — the agent's transcript and the pod
logs — back before the fetch; a failed capture, or a run that harvested
nothing at all, also skips the final `rm`, and the second case changes
the exit code — see "Reading a run back" below.

`wait` and `collect` are those second and third phases as first-class
verbs, and they exist for the fan-out that `run`'s single blocking call
cannot serve: a caller launching five runs at once wants to submit all
five, then wait, then collect — and the only way to get the wait and
collect logic before these verbs existed was to block on `run`, one run
at a time.

`wait --branch NAME [--timeout SECONDS]` polls the same sentinel with the
same timeout, pod-death and job-failure detection, and on success prints
the agent's exit code to stdout — and nothing else to stdout — and exits
0. A non-zero exit from `wait` is reserved for the wait itself having
failed, never the agent's exit status: an agent that ran to completion
and exited 3 is a *successful* `wait` that prints `3`, the same
distinction a local harness makes between the run and its child. A
caller probing in a loop must read the code: exit `2` is *terminal* —
the run can never complete through this `wait` again (pod `Failed`, pod
`Succeeded` and exited, Job `Failed` condition, pod gone, malformed
sentinel) — give the run up; exit `1` is the probe's own deadline with
the run possibly still going, or a usage error — probe again.

A terminal (exit `2`) `wait` that is not `--probe` also removes the run's
claude proxy and its token Secret once the pod is known — nothing is left
to refresh that token, and nothing will use it again. `--probe` never
deletes anything, on any exit code, and a timeout (exit `1`) leaves the
proxy and token up for the still-running pod. Either way the Job, the
agent pod, and its scripts ConfigMap are left in place for inspection; see
"the claude token keeper" below for the proxy/token lifecycle in full, and
`rm --branch` removes whatever a given case left behind.

Because a *standalone* `wait` may begin after the run already finished,
it also treats a `Succeeded` pod as terminal: at that point the entrypoint
has exited — idled out its TTL, or exited right after a successful fetch —
its container is gone, and the sentinel can no longer be read through
`kubectl exec`. `wait` fails fast instead of polling a run that can never
become executable again. Note that the exit code is not the only thing
unrecoverable in this state: `fetch` and `collect` move data through that
same `kubectl exec`, which cannot run against an exited container, so work
that was not fetched before the container exited is unreachable through
this tool. The by-hand advice is a `kubectl logs` pointer for inspection
and then the `rm`. `run` never reaches this case, since it waits while the
run executes.

`collect --branch NAME [--outbox-dir DIR] [--outbox-max SIZE]
[--review-loop N] [--keep] [--run-dir DIR] <project-path>` does everything `run` does
after the wait: the review-loop outcome read (only when `--review-loop N`
is given and non-zero — an omitted or zero flag reads nothing at all),
the evidence pull-back, the outbox pull-back, the `fetch`, and the final
`rm` (skipped under `--keep`, and also skipped — for a different reason —
when the evidence capture failed or the run harvested nothing). It prints
no agent exit code — it does not know it — and the `run complete` line
stays with `run` for exactly that reason. A zero-harvest run ends in
exit 3 rather than the collect's usual 0; see "Reading a run back"
below.

`fork-sandbox.sh --k8s` dispatches to exactly this `run` verb: it resolves
and validates the harness and model the same way a local run does — the
one exception a model-less pi run, whose model the pod discovers and
whose endpoint this script's install-mode-aware validation resolves
(`--endpoint`, `K8S_DEFAULT_ENDPOINT` in `k8s.env`, or the single
registered endpoint — refused on a legacy install) — then builds the
argument list above, and `exec`s
this script — no local clone or tmux
runner ever starts (the review loop, unlike those two, DOES run on this
path — see "The cluster review loop" below). Most of `fork-sandbox.sh`'s
other flags describe that local machinery and have nothing to attach to on
a cluster run, so `--k8s` refuses each of them by name (`--harness` values
other than `pi`, `--prompts-dir`, and several more) rather
than accepting and silently dropping it. The flags `run` itself accepts are
the ones that are carried, `--checkout REF` among them — the dispatcher
forwards it, and the push description below says what it does. See the
`--k8s` entry in
`fork-sandbox.sh`'s own header for the full list and the reasoning, and
`skills/fork-sandbox/SKILL.md` for when a cluster run is the right choice.
This script itself stays the direct entry point either way — `install`,
`submit` and `fetch` are unaffected, and `run` behaves identically whether
invoked here or through the dispatcher.

## This is a run mode, not a backend

The natural first guess is a third backend beside `bwrap` and `container`.
It does not work, for two reasons that are both about *locality*.

**`--bind-ro PATH` assumes the thing running the command can see `PATH`.** On
one machine that is free. Across a network it is not, and the layers above lean
on it hard: the clone itself, the git alternates object store that a
`git clone --shared` reads all of its history through, `node_modules`, the model
cache, the browser cache. Several are gigabytes. None of them become ConfigMaps.

**The work returns by `git fetch` from a bind-mounted clone**, which needs the
submitting machine and the sandbox to share a filesystem.

So a backend would only work where the client and the cluster share storage.
More importantly, it would not deliver the thing worth having: with a backend,
every run still needs one particular machine awake, holding the clone and
performing the fetch. That is not a fleet.

The unit that should move to the cluster is the **run** — clone, provision,
agent, return a branch, die. In a cluster **the pod already is the sandbox**:
the pod spec supplies the namespaces, the filesystem policy and the egress
control that a backend supplies locally. Wrapping a backend inside a Job means
isolating twice and inheriting host-path assumptions in exchange for nothing.

The backend contract in [sandbox-backend.md](sandbox-backend.md) therefore stays
honestly local. This is a different verb at a different layer.

## The shape

The client submits a Job. The pod's initContainer verifies its own egress
policy, then the main container waits for the client to push the repository
in, runs the agent, and commits. The client fetches the branch and the pod
idles out or is removed.

| | Local run | Cluster run |
|---|---|---|
| Isolation | bwrap, or a container | the pod spec |
| Toolchain | host `/usr`, or the image | the image |
| Agent's credentials | the model token, or none | **none** — see "Model access" below |
| Git write credential | **none** — it commits, it cannot push | **none** — the same |
| Repository arrives via | a `git clone --shared` of the origin | `git push` over `kubectl exec`, in — see below |
| Files arrive via | `--bind-ro` of a host path | `--context-ro`: `git push`-style push over `kubectl exec`, into `/work/context` — see "Getting files in" below |
| Work leaves via | `git fetch` from the clone | `git fetch` over `kubectl exec`, from the pod's clone |
| Services reach it via | unix-socket bridges | Services, narrowed by NetworkPolicy |
| Egress pin | pasta, or blackhole routes | NetworkPolicy, sealed by default to DNS and the proxy (widened per `K8S_AGENT_ALLOW_NS`), plus an initContainer self-test |
| Exit status | the process's | the terminated container's `exitCode` |

The client is whatever submits: a workstation, or a CI job holding a kubeconfig.
Nothing in the design requires a dedicated orchestrator pod, and adding one
would put a long-lived credential somewhere it is not needed.

## Credentials: the property that must not invert

Every layer of this system states the same property: **the sandbox holds no git
write credential and cannot push.** Work leaves as files, through the one
writable path that outlives the run. That is what makes it safe to hand an
unattended agent a whole repository.

An earlier sketch of this design had the pod return work by **pushing to a
remote**, and described that as simpler than the local flow. It is not simpler;
it is a different trust model. Pushing puts a write credential inside the blast
radius — inside the one process in the system deliberately built to hold none.
That would be the largest single regression available to this project, and it is
rejected.

What replaces it is the arrangement the local flow already uses, unchanged: the
agent commits to a clone it owns and never pushes anywhere, and something
outside the blast radius reads the result out.

**v1 goes further than the original plan here: the agent pod holds no
credential at all, not even the model token.** The design as first written
said the pod "does hold exactly one secret, the model API token." That is no
longer the arrangement — see "Model access: three modes, one built" below.
The pod carries a literal placeholder string where a key would go; the one
thing in the namespace that ever holds the real key is a proxy this repo
ships, and the pod cannot reach anywhere else on the internet to spend it even
if it were compromised.

## Getting the work back without a credential

git can fetch over an arbitrary transport, which removes the need for a server:

```bash
git -c protocol.ext.allow=always fetch \
    "ext::kubectl --context=CTX -n NS exec -i POD -- git-upload-pack /work/clone" \
    refs/heads/BRANCH:refs/heads/BRANCH
```

`ext::` hands git's pack protocol to any command's stdio. There is no git
daemon, no Service, no Ingress, no port-forward, and **no new credential** — it
reuses the cluster RBAC the operator already has, and `git` is already in the
image. A CI job with a kubeconfig can do this as easily as a workstation.

**A named gotcha, confirmed against a real cluster: `ext::` needs an explicit
flag.** Git disables the `ext::` transport by default — hardening added after
the git protocol CVEs — so an unadorned push or fetch against an `ext::` URL
fails with `fatal: transport "ext" not allowed`. The fix is
`-c protocol.ext.allow=always`, scoped to the single command with git's own
`-c`, never set in global config and never exported as `GIT_ALLOW_PROTOCOL`
for the whole session — the relaxation should last exactly one command, since
it is a real hardening measure being deliberately relaxed rather than a false
alarm to silence permanently. `scripts/fork-sandbox-k8s.sh` passes it on both
the push and the fetch path; anyone hand-running a recovery fetch outside the
client will hit the same error and should add the same flag. Separately:
`kubectl exec` must be given `-i` and **never `-t`** — a tty applies
line-discipline translation to what has to stay a binary pack stream, and
would corrupt it.

This needs the pod to still exist when the client fetches, which is the one
constraint it imposes:

- **v1: the pod idles after the agent exits**, holding its clone, until it is
  fetched or a deadline (`K8S_RUN_TTL`) expires. No PVC, no second workload.
  The cost is a pod occupying scheduling capacity for the TTL, and the work is
  lost if the node fails. `fetch` also signals the pod once it has collected
  the branch, so a successful fetch usually ends the idle early rather than
  running out the full TTL.
- **Upgrade path: a PVC plus an on-demand results pod.** The Job completes
  cleanly, the work survives the node, and a short-lived pod mounts the volume
  when someone fetches. More moving parts; worth it once runs are routine.
  Not built in v1.

### The upstream rule

`fetch` and `collect` also point the fetched branch's upstream at whatever
the origin repo's branch was tracking when the run was submitted, falling
back to the remote default branch if it was not tracking anything. This is
best-effort — a failure to set it never fails the fetch itself, since
`collect` calls `fetch` internally and both go through the same code path.

## Getting artifacts back: the outbox

`fetch` gets the branch back; it says nothing about anything that is not a
commit — a screenshot, a rendered report, a coverage tree. `run` also pulls
back `/work/outbox` from inside the pod, over the same `kubectl exec`
channel `fetch` uses, and lands it at `--outbox-dir`'s path on the host —
default `<run-dir>/outbox` for a run with a run directory. A standalone
`collect` uses `/var/tmp/claude-scratch/forks/k8s-<safe-branch>/outbox`,
cleared first so a re-collect never carries an earlier run's files. This is
the cluster counterpart of the local sandbox's own unconditional
`$run_dir/outbox`: a place for something a human will look at that does not
belong in a commit, described to the agent in `fs_emit_prompt_preamble`'s
"## Artifact outbox" preamble section. That section also tells the agent to
append each clean-tree test-suite run to `test-runs.jsonl` there (the
[test-run ledger](test-ledger.md)); the file comes back with the rest of the
outbox, but nothing in the pod reads it yet.

The pull-back is:

- **Before the branch fetch.** `run` reads the pod's outbox over `kubectl
  exec` before it fetches the branch, because the fetch is what ends the
  pod: it touches `/work/.fetched`, the marker the pod's idle loop exits
  on, and a `kubectl exec` into a completed pod fails. The read is
  therefore bounded with a kubectl request timeout so a hung connection
  can delay the fetch but not hang it.
- **Capped, default 64 MiB, raisable per-run.** An outbox is for a handful
  of screenshots or a report, not a build artifact or a dataset; `run`
  reads the pod's tar stream up to the cap plus one byte and refuses the
  whole thing if it is over. The default lives in `FS_OUTBOX_MAX_BYTES`;
  raise it with `--outbox-max SIZE` on `submit` or `run` (bare digits mean
  bytes, or use a `K`/`M`/`G` suffix — `512K`, `256M`, `2G`) for a task
  expected to produce a larger dump. There is no upper ceiling — whoever
  raises it is the one accepting the disk cost. The effective value is
  threaded everywhere it matters, not just the client's own check: the
  `OUTBOX_MAX_BYTES` a pod checks itself against before its run is done,
  the extraction guard's cap below, and the figure the "## Artifact
  outbox" preamble section states to the agent, so a raised cap can't
  leave any of those still quoting the default. It is also recorded
  alongside the outbox's actual size in `run.env` and `summary.json`, so a
  run can be read back later against the budget it actually had.
- **Guarded before extraction.** `fork-sandbox-k8s-outbox-extract.sh` lists
  every entry in the tarball and rejects the whole archive — no partial
  extraction — if anything is an absolute path, has a `..` path component,
  or is a symlink or hard link. Untarring a stream from an untrusted pod
  onto the host is a path-traversal sink of exactly the shape `kubectl cp`'s
  own CVEs have had; the extraction script's own header comment has the
  full reasoning, including why listing every entry up front catches a
  symlink-then-write escape that per-entry extraction-time checks alone
  would miss. The same listing pass also sums every member's DECLARED size
  (from `tar -tvf`'s size column, not the archive's own byte count) and
  refuses the whole archive if that sum is over the cap, and refuses it
  outright past `FS_EXTRACT_MAX_ENTRIES` (default 20000) entries — a
  sparse member lists at its full logical size in a GNU tar archive far
  smaller than that size on disk, so the byte-spool cap alone does not
  catch one, and a many-small-entries archive costs real wall-clock time
  to walk even when every entry is individually harmless.
- **Best-effort.** A failure anywhere in the pull-back — the exec failing,
  the size cap, the extraction guard rejecting the archive — warns and
  falls through rather than failing the run. Retrieving artifacts must
  never cost the branch itself.

A run whose job is to produce an artifact — render a page, screenshot it —
needs something in the pod that can do that, a browser in most cases, and
the base image deliberately does not carry one; see
[images/sandbox/Dockerfile](../images/sandbox/Dockerfile)'s own header. Name
a custom image built `FROM` that base, with `K8S_IMAGE` — see "Bringing your
own image and registry" below — rather than adding one to the base image
everyone else's runs also pull.

## Reading a run back: the evidence, the reap, and the zero harvest

Reaping a run is destructive: when `rm` fires, the pod's transcript and
logs go with it. So `run` and `collect` do three things in a fixed order
around that moment.

**The evidence pull-back.** Before the branch fetch — the same reason as
the outbox: the fetch is what ends the pod, and `kubectl exec` into an
exited container fails — `run` and `collect` read back the agent's own
transcript: `/work/events*.jsonl` (one per review-loop leg — `events.jsonl`
the coding leg, `events-review-N.jsonl` and `events-fix-N.jsonl` the legs
after it) plus the agent's
stderr log (`pi-stderr.log` or `claude-stderr.log`) — and land it in an
`evidence` directory **sibling to the outbox**, e.g. `<run-dir>/evidence`.
Alongside the transcript files,
the same directory holds `pod-log-<container>.log`: the `kubectl logs`
capture of every container in the pod, main and initContainers. That
second half exists because what the entrypoint did *before the agent ever
ran* — the model discovery, the context extract — is narrated only into
the pod log, where nothing else carries it.

The pull-back gets the same treatment as the outbox: bounded by a kubectl
request timeout so it can delay the fetch but not hang it, capped at a
fixed 64 MiB (`FS_RUN_EVIDENCE_MAX_BYTES`) — a transcript that is that
large is information in itself — and extracted through the same guard
that refuses the outbox. It is best-effort like the outbox — a
failed pull-back never costs the fetch — but it is not *ignored* like the
outbox's failure: see the next rule.

**The reap rule on failure.** If the evidence pull-back fails — the
transcript read, or its guard rejecting what came back — the run is **not
reaped**, even without `--keep`. Reaping would destroy the only record of
what the run did, and whatever still remains in the pod is exactly what is
worth inspecting. The output is a loud block pointing at `kubectl logs`
and, for when inspection is done, the manual cleanup:
`fork-sandbox-k8s.sh rm --branch NAME`. `--keep` keeps working unchanged
over this: it still keeps, under its own message, so a run you were keeping
anyway is not made scarier than it is. The outbox's failure rule is
untouched — an artifact failure never costs the branch — because a failed
outbox pull is not evidence the run is broken, while a failed transcript
pull usually is.

What "kept" never means, on any of these three endings (a failed evidence
pull-back, a zero-harvest run below, or a plain `--keep`), is that the
run's **credentials** stay live too. The agent has already finished by the
time `collect` runs any of them, so nothing left running still needs this
run's per-run proxy or the Secret holding the operator's live access
token — every one of these endings tears both down unconditionally, and
says so, while still leaving the Job, the agent pod and the scripts
ConfigMap in place for inspection (or, under plain `--keep`, leaving those
three in place too). Only the fourth ending — nothing suspicious, evidence
captured, no `--keep` — reaps everything, via `rm --branch`.

**A pod that never got that far.** The evidence pull-back above only runs
once `wait` sees the run finish — but a pod that dies before any leg (a
Failed pod, or a Failed job condition) never reaches it: `wait` itself
exits 2 first, and `collect` never runs. For exactly that case, `wait`
captures the agent container's own log directly. When given `--run-dir`
(as `run` always passes, and a
cluster postmaster's own wake does too), the full log is saved to
`<run-dir>/evidence/pod-log-agent.log` — the same path a cluster
postmaster's `pm_wake_exit_record` already reads for a k8s wake's own
failure tail (see [docs/cluster-postmaster.md](cluster-postmaster.md)).
Best-effort, like the pull-back above: a failed log read never changes
`wait`'s own exit code.

**The zero-harvest suspicion.** A run that ends with all three of these
is flagged **SUSPICIOUS** and treated differently:

1. the agent's own exit code was 0 (read from the sentinel — a non-zero
   exit already reported itself loudly, and re-flagging it would only
   confuse the signal);
2. the fetch brought back zero commits. The measure is the sha the submit
   push created on the pod, read from the pod's bare repository, which
   the agent never writes to, so its branch tip is still that base: the
   run produced no commits exactly when the fetched branch lands at that
   sha. The base is read on every collect, first and re-collect alike,
   because neither of the other candidates answers the run's question:
   the first collect has no local ref to compare (the fetch itself
   creates it, at the pod's tip even for a run that committed nothing),
   and a re-collect's local ref, compared before and after the fetch,
   answers "did THIS fetch land new commits" -- which for a re-collect
   of a branch whose commits an earlier collect already delivered reads
   "no" while the run plainly produced them.
3. the outbox holds no file the agent wrote.

Condition 3 is *not* "the outbox is empty": the entrypoint itself writes
`/work/outbox/.fork-sandbox-model` to record its model discovery, so a
dead seat's outbox always holds exactly that one file, and a bare
emptiness check would never fire. The count instead excludes a small list
of files the operator's own tooling writes — `FS_OPERATOR_OUTBOX_FILES`
in the script, currently `.fork-sandbox-model` only, and the place a new
entry gets added if the entrypoint ever writes more. That list exists
solely for the suspicion check; it is never used to filter the pull-back
itself, which still lands every file the pod's outbox held. The check is
likewise silent when the outbox read itself fails, or the extraction
guard refuses the archive (a link entry, an absolute path, a `..`
component): none of those can establish "the outbox holds no file the
agent wrote", and an undecidable check does not report a suspicion.

A zero-harvest run is the signature of a seat that started and did no
work — typically a launch whose context was empty or wrong, an agent that
reads it, finds nothing to do, and exits without complaining. What that
run gets: its job is **kept**, not reaped; the same manual `rm` advice;
and a non-zero exit (3) from `run`/`collect`, so an orchestrator or a
fan-out harness sees the failure in its exit code instead of having to
read the transcript. The transcript itself, when captured, is where the
explanation lives, and the block points at it. `--keep` does not soften
this: a kept run is kept either way, but a dead run is reported and exits
3 under `--keep` just as without it — the flag controls the reap, and a
zero-harvest verdict does not depend on one.

No single condition is suspicious on its own: a review-panel seat commits
nothing (condition 2) yet writes its verdict to the outbox, so condition
3 is not met; a harness-erroring agent (condition 1) exits non-zero; an
artifact-only task may produce a file and no commits. It is the
*conjunction* that marks a dead seat.

### Watching a run live: `peek`

Everything above reaches a run's transcript only at collect, after the
run is already over — the whole point of the evidence pull-back is that
it happens right before the fetch ends the pod. Something watching a run
while it is still going — a caller holding the run directory `submit`
printed, polling every few seconds — has no host-side copy of anything
yet. `fork-sandbox-k8s.sh peek <run-dir> [--after BYTES] [--max BYTES]
[--file NAME]` is the read-only answer: it never writes to the pod, the
cluster or the run directory, never reaps and never changes run state,
so it is safe to call from a polling loop. It needs the same RBAC `say`
and `fetch` already need in the run's namespace — list/get on pods, plus
`pods/exec` — and grants nothing beyond that.

Unlike every other per-run verb, `peek` takes the run directory itself
rather than `--branch`: that is the handle a caller watching a run
already has, and `peek` reads `BRANCH` (and, for a composed `--run-dir`
run, the `RUNNER=1` marker — see "Composed pipelines on `--k8s`" below)
back out of `run.env` rather than asking the caller to track either
separately.

**Which file, and why that one is "the leg running now."** A single-leg
run's transcript lives at `/work/events*.jsonl` inside the pod, the same
files the evidence pull-back above reads, and lands at
`<run-dir>/evidence/` once `collect` runs. `peek` treats the
`events*.jsonl` entry with the newest mtime as the active leg's own
file: a fresh leg always truncates its own file before writing a byte
(`run_leg` in `fork-sandbox-runner.sh`; the top-level `events` file in
`fork-sandbox-k8s-entrypoint.sh`), so the leg running now always owns the
newest one, and a finished leg's file stops growing and falls behind.

A composed run's finished transcripts land directly in `<run-dir>`
itself, unchanged, as one of the allowlisted artifacts "Composed
pipelines on `--k8s`" describes — but that is only true once a leg is
*done*. While it runs, that leg is a separate "leg" container (see
`fs_run_leg_split` in `fork-sandbox-runner.sh` and "Composed pipelines on
`--k8s`" below): `run_leg` truncates `RUN_DIR`'s own `events*.jsonl` to
empty before the leg starts and only fills it, in one burst, after the
leg reports done, so that file stays empty for the leg's entire run. The
leg's actual live stdout instead lands at
`$K8S_LEG_HANDOFF_DIR/<n>-<token>/stdout` in the leg-handoff volume —
read-only in the agent container `peek` execs into — so a composed run's
`peek` reads that file instead, for the highest-numbered request under
`RUN_DIR/.leg-req` whose token exists. That counter and its tokens are
written only by the trusted agent container (`RUN_DIR` is read-only in
the leg container), so a leg can never forge or race ahead of either one,
even though the handoff volume itself is leg-writable. The name `peek`
reports back for a composed run, `events-leg-<n>.jsonl`, is synthetic —
nothing by that name exists in the pod — it exists only so the `--file`
round-trip still matches the fixed `events*.jsonl` pattern and still
changes exactly when the request number does.

Either way, only a plain, non-symlinked regular file is ever a
candidate — anything else is read as "nothing there yet," never
followed. This matters for a single-leg run because the agent controls
the contents of its own working tree and the agent container can hold
mounted Secrets; it matters even more for a composed run's handoff
stdout, because that volume is leg-writable, so a leg could otherwise
swap its own stdout (or its request directory) for a symlink reaching
into the agent container's filesystem rather than its own. A check
before the read alone would leave a race, so the file is opened once and
every read goes through that open descriptor, kept only when it resolves
to exactly the expected path.

**The three "nothing to show" cases are one case, not three.** The pod
not existing yet (never started, or already fetched and removed), the
pod existing but its agent container not having started yet (or having
already exited) — which surfaces as the one `kubectl exec` beyond the
pod lookup simply failing — and no leg having written a transcript yet
all print nothing on stdout and exit 0, with no stderr either. A caller
polling in a loop should never have to special-case any of these
separately from "check back later." The one thing that is NOT folded
into this is the cluster being unreachable on the pod lookup itself,
which is a real, loud, non-zero exit, same as a missing or invalid run
directory or a bad flag — `peek` tells "the API answered: no pod" apart
from "could not ask" the same way `wait --probe` already does (see
`k8s_probe_find_pod`). Two exec failures are loud too: an exec that
times out, and one the cluster forbids because the caller lacks
`pods/exec` in the run's namespace. Either would otherwise look like
"nothing yet" forever.

**The offset/file trailer.** On a call that found a transcript, the last
line on stderr is always `peek: file=<basename> next=<offset>` — `next`
is the `--after` to pass on the following call, and `--file` is that
call's own basename, echoed back for the caller to pass in turn. `--file`
is compared against whichever file is current now, never used to select
one: when the leg has moved on since the caller's last poll, `--file`
no longer names the current file, and `peek` reads the new one from byte
0 regardless of what `--after` said — an offset never carries across a
leg change. Otherwise the read picks up where it left off. `--max`
(default 32 KiB — tens of KiB, never MiB, so neither a hung API server
nor a huge transcript can flood or hang a poller) bounds how many bytes
one call returns, and the read is always trimmed to end on the last
complete line it found, so the caller never has to reassemble a half
line across two calls — except when a single line already exceeds
`--max`, in which case that capped slice goes out anyway, so a
pathological transcript still makes progress one `--max`-sized bite at a
time instead of stalling forever on a line break `--max` will never let
it see.

Every `kubectl` call `peek` makes — the pod lookup and the exec alike —
carries a request-timeout bound, the same discipline every other bounded
read in this file follows. The exec also runs under a hard `timeout`,
because a request timeout does not bound an exec stream that is already
open.

## The durable run log

Every local `fork-sandbox.sh` run ends by appending one line to
`~/.claude/sandbox-runs.jsonl` (see `sandbox-run-log.py`'s own header): a
row a caller queries later with `list`, `show` and `stats`, and judges by
hand with `verdict`. A `--k8s` run used to append nothing at all -- not a
degraded row, an *absent* one, so a query like "has a seat been silently
failing for weeks" came back clean while being structurally incapable of
seeing a cluster run in the first place. `submit` and `collect` fix that
by giving a cluster run the same kind of row a local run gets, read by the
same unmodified tool.

**The run directory is the join.** `sandbox-run-log.py record` does not
take fields on its command line -- it takes `--run-dir` and reads what
that directory contains (`run.env`, `task-meta.json`, `handoff.md`,
`handoff-original.md`, `summary.json`). A `--k8s` run had no such directory to hand it. `submit`
now creates one, in exactly the shape a local run's own run directory
takes: `mktemp -d` under the same
`/var/tmp/claude-scratch/forks/claude-fork-sandbox.XXXXXX` template
`record`'s own path gate requires. Into it, at submit time, go:

- `run.env` -- the fallback shape `record` reads when `summary.json` is
  missing, carrying `mode`, `harness`, `network`, `model`, `image`,
  `image_source` (see "Per-project and per-run images" above), `branch`,
  `origin_repo` and `base_sha` (the revision the branch is about to start
  from -- `--checkout`'s resolved sha, or this repo's HEAD), plus
  `claude_credentials_source` and `claude_credentials_via` for a
  `--harness claude` run (see
  [docs/credential-balancing.md](credential-balancing.md)).
- `run.env` also carries the **push marker** `resume` reads: submit writes
  `INPUTS_PUSH_EXPECTED=true` at the file's first write, and
  `INPUTS_PUSH_COMPLETE=true` the moment the run's inputs have been pushed into
  the pod and the pod told they are complete. `resume` -- which a restarted
  cluster postmaster's adopt path runs -- refuses a run that has the first key
  and lacks the second: its submitter died mid-submit, so the pod never got
  its input and gives up on its own. The refused run's cluster objects are
  deleted by its branch label, as `submit`'s own failure cleanup does, and
  `resume` exits 2, the code adopt already gets for a run with no pod to adopt.
  A `run.env` with neither key (written by a `submit` that predates the marker,
  possibly still live on a cluster) is adopted exactly as before, which is
  what makes the change safe to roll out with seats in flight.
- `run.env`'s first write also carries `k8s_submit_pid` and
  `k8s_submit_pid_start`: the submitting process (a bare `submit`, or the one
  inside `run`/`resume`) and its start time, with the same meaning as the
  `k8s_client_pid` pair. They are a liveness signal for `status` only, never
  a kill target, and are read only while the push is incomplete. A bare
  `submit` still records no `k8s_client_pid`. The submit also holds an
  exclusive `flock` on `DIR/.submit.lock` over the same window (from that
  first write until `INPUTS_PUSH_COMPLETE`), which backs the pid up for a
  `status` reader in another pid namespace, the way `.driver.lock` backs up
  `k8s_client_pid`.
- `task-meta.json` -- present only with `--task-meta`, the same flag and
  the same meaning as the local path's own (see "Recommended --task-meta
  fields" in `sandbox-run-log.py`'s header). `--task-meta` used to be
  refused outright with `--k8s`, for the very reason this section exists:
  it is folded into a row that did not exist. It no longer is --
  `fork-sandbox.sh --k8s` forwards it unchanged to `fork-sandbox-k8s.sh
  run`, which threads it to `submit`.
- `handoff.md` -- the rendered prompt, captured **at submit time**:
  the prompt `record` hashes and archives, matching the local run-log
  contract. Its Browser section is a marker until the pod expands it (see
  below). The pod receives the same bytes, except that multiple terminal
  newlines are normalized to one (see "The prompt's carrier" below for
  how it gets there). It is not read again
  later, so the caller may edit or remove the original while the run is in
  flight.
- `handoff-original.md` -- the operator's raw handoff file, also captured at
  submit time. It preserves the original brief separately from the rendered
  prompt in `handoff.md`.
- `run-source` -- written only when `FORK_SANDBOX_RUN_SOURCE` is set in
  the launching shell, exactly like the local path's own marker. The
  project's `--k8s` suite directs fixture `record` calls to an isolated
  `HOME`, which cleanup deletes; it still tags those rows `source=test` to
  exercise the same provenance filtering as the local-path test suite.

Browser-bearing pod prompts get a `## Browser` section when handed to a
session. The pod checks its own image for a system chromium at that point,
so a browser installed on the submitting host does not affect the result.
`FORK_SANDBOX_BROWSER=0` or `none` on the host forces the no-browser message.
When chromium is found, the prompt names the path resolved inside the pod and
instructs the session to pass `--no-sandbox`: the pod runs as a non-root user,
disables privilege escalation, and drops all capabilities, while user
namespace support can vary by cluster. The default image has no browser;
a custom image may include one.

`submit` prints the directory's path on a line shaped exactly like the
local launcher's own (`  run dir:  <path>`), as soon as the directory
exists -- not only once submit finishes -- so a submit that dies later
(context spool, repository push, any `kubectl create`) still leaves a
printed, attributable path rather than an orphaned directory nobody
learned about. A caller that fans out -- an external panel launcher
calling `submit`/`wait`/`collect` directly rather than blocking through
`run` -- scrapes it with the identical `sed -n 's/^  run dir:  *//p'`
the local path uses. This project's own postmaster does not do this: it
launches only the local `fork-sandbox.sh` and has no cluster fan-out of
its own yet.

**`collect` finalizes it.** A new, optional `--run-dir DIR`: absent, it
behaves exactly as it always has, writing and recording nothing; given
the path `submit` printed, it writes `summary.json` -- with everything
now known -- and calls `sandbox-run-log.py record --run-dir DIR`. `run`
threads the two automatically, reading the directory its own `submit`
phase created (a module-global `cmd_submit` sets as its last action,
since it is a plain bash function call rather than a subprocess whose
output would otherwise need capturing) and handing it to its own
`collect` phase. This runs **before** the zero-harvest check, not after:
a run that produced nothing is exactly the case a query like "has a seat
been silently failing" needs to see, and code after `exit 3` never runs.

A run whose pod dies or times out never reaches `collect` at all -- `wait`
itself exits non-zero, before there is anything to fetch or an outbox to
pull. `run` still records that run: rather than call `collect`, it invokes
`sandbox-run-log.py record --run-dir DIR` directly against the directory
`submit` created, with no `summary.json` written. `record` falls back to
`run.env` in that case (the same fallback the local path's own run offers
it), so the row still carries `harness`, `network`, `model`, `branch`,
`origin_repo` and `base_sha` -- everything `submit` already knew, plus
`claude_credentials_source` and `claude_credentials_via` for a
`--harness claude` run -- with the same `summary_missing: true` marker any
other summary-less run carries, and `exit_code` simply absent, since none
is known. This is
the same "a seat silently failing" case the log exists to surface, so a
dead or timed-out run gets a row instead of vanishing.

`summary.json`'s fields, decided:

- `mode: "run"` -- a cluster run *is* a run.
- `network: "cluster"`. The local vocabulary is `pinned` / `sealed`,
  which describe host sandbox mechanisms; a pod's reachability is
  enforced by a NetworkPolicy instead, so it is honestly a third thing.
  Putting the cluster-ness on `network` rather than on `mode` keeps one
  axis per fact: `stats --by network` answers "how much ran in-cluster"
  directly, and `stats --by harness` stops splitting one binary across
  two names (the same reasoning `sandbox-run-log.py`'s own
  `normalize_network` already applies to a historical `harness="pi-local"`
  row). `record`'s read-time normalizer only rewrites that one historical
  shape, never a row that already carries a `network` key, so a
  `network: "cluster"` row passes through untouched.
- `harness`, `model`, `branch`, `origin_repo`, `base_sha` -- harness and
  model are read back from `run.env` (only `submit` knows them; `collect`
  does not take them as arguments), the rest as `collect` already knows
  them for the zero-harvest check.
- `claude_credentials_source`, `claude_credentials_via` -- lifted from
  `run.env` the same way, present only for a `--harness claude` run (see
  [docs/credential-balancing.md](credential-balancing.md)).
- `exit_code`, `commits` -- the agent's own exit code (from the
  `.run-complete` sentinel) and a `git rev-list --count` between the
  pushed base and the fetched tip, the same measure the zero-harvest check
  itself uses.
- **cost and tokens:** for a legacy Claude seat, `collect` reads the
  captured `events.jsonl` with the same formatter a local run uses.
  `cost_usd` is the coding session's reported dollar cost, including
  priced attempts before a transient-error retry, and
  `total_cost_usd` adds separate continuation, review and fix session costs
  only when every such session reports a price. A review or fix leg run by
  pi, or any other unpriced sibling stream, leaves `total_cost_usd` null
  even when `cost_usd` is known. `usage` and `usage_source: "claude"` carry
  the coding session's token counts. A missing dollar figure stays null; when the result has
  tokens but no price, the tokens still reach the summary. Other legacy
  harnesses have no cost or token accounting in this path.
- **`uncommitted_files`/`uncommitted_files_list`: omitted entirely, for a
  different reason than cost -- not unmeasured, structurally moot.** On
  the fixed-skeleton (legacy) shape above, the pod IS the sandbox, so the
  entrypoint runs `commit_uncommitted_work` directly after the coding leg
  and again after the review loop: whatever either left uncommitted is
  swept into a fixed-message commit before the pod ever idles for the
  fetch. A local run has no such backstop (its session's own turn ending
  is the only signal it gets), which is what `uncommitted_files` exists to
  catch there -- see `README.md`'s "How a run works". Adding the same
  field here would report `0` on every run by construction, which is not
  a fact worth a key. A composed run (see "Composed pipelines on `--k8s`"
  below) has no `commit_uncommitted_work` sweep either way -- it matches
  local behavior instead of this shape's, and that difference matters
  more there, so it is called out separately in that section rather than
  folded into this one.

**The append is best-effort**, on both paths: a machine without
`sandbox-run-log.py` on `PATH` or under `$HOME/.claude/scripts/` skips it,
and a `record` invocation that itself fails only warns. A run that
finished must never be reported as failed because a log append broke --
the same posture the local launcher already takes.

**The run directory is not removed by this script.** Unlike every other
per-run resource `collect` (or its own cleanup) reaps, this directory
outlives the Job and the pod: its basename is the run id an orchestrator
later attaches a verdict to (`sandbox-run-log.py verdict <run-id>`), and
it is what `collect`'s own `record` call reads. It is removed by the
orchestrator after review, exactly like a local run's own run directory.

## Re-adopting a run whose host-side driver died

`fork-sandbox run --k8s ...` is one host process start to finish: it
`exec`s into `fork-sandbox-k8s.sh run`, which is `submit`, then `wait`,
then `collect` -- the same single process throughout (see "The durable
run log" above for how `k8s_client_pid` records it). If that process dies
mid-run -- the machine or container hosting it restarts, the operator's
terminal closes, a consumer's own pod gets rolled -- the agent pod keeps
working, but nothing is left waiting on it or watching for it to finish.
Left alone, the pod idles out its `K8S_RUN_TTL` and exits, and whatever it
produced is gone: nobody ever reads the sentinel at `/work/.run-complete`,
pulls the evidence or the outbox back, or fetches the branch.

A real consumer hits this: an app that runs notes as `--k8s` runs from
inside its own pod, keeping each run's directory on a persistent volume
and polling `fork-sandbox-status.sh --json` for it. Rolling out a new
image for that app kills the driver of whatever run was in flight. Before
the change described here, `status` read that run as `abandoned` --
mapped to `state: "failed"` in `--json` -- indistinguishable from the
agent itself having failed, while the pod worked on for up to
`K8S_RUN_TTL` more minutes with nobody coming to collect it.

**`orphaned`: a new state for exactly this gap.** When a `--k8s` run's
driver is dead (`k8s_client_pid` in `run.env`, paired with
`k8s_client_pid_start`, fails `fs_k8s_driver_alive` -- see `adopt`'s own
"refuses while the run's own recorded driver is still alive" below for why
a bare pid check is not enough) and no process holds its `.driver.lock`,
no exit code was ever recorded, and the
run's submit already finished pushing its inputs
(so this is not the separate, pre-existing "the submitter died before the
pod got its inputs" case -- see "The durable run log" above),
`fork-sandbox-status.sh` now asks the cluster, once, bounded: a single
`kubectl get pod` carrying `--request-timeout`, read-only, never writing
or executing anything it gets back. If the pod still exists and has not
exited, both plain `status` and `--json` report `orphaned` instead of
`abandoned`/`failed`. If the cluster cannot be asked at all -- no
`k8s.env`, no `K8S_CONTEXT` in it, no `kubectl` on `PATH`, or the call
itself fails -- this keeps today's answer (`abandoned`) rather than guess
either way. An ordinary run, whose driver is alive, never reaches this
probe at all, so it costs nothing for the common case.

**`failed`, with a reason, when there is truly nothing left.** When the
same dead-driver probe instead finds the pod has already exited
(`Succeeded` or `Failed`) or is gone outright (no pod answers to this
run's label), the state stays `failed` -- unchanged, and correctly so:
the pod held the only copy of the run's clone, so once it is gone there
is nothing to re-adopt, the same "impossible" case the top of this
project's own design already calls out. What is new is that `--json` now
adds a `reason` key (`"the pod finished before anything collected it"` or
`"the pod vanished before anything collected it"`) so a polling consumer
can tell that apart from an ordinary agent failure -- "the agent failed"
from "nobody collected it" -- without guessing from the absence of a
`summary.json` alone.

**`fork-sandbox adopt <run-dir>`** does, from an orphaned run's directory,
exactly what the dead driver would have done from that point on: wait for
the agent, collect (evidence, outbox, the branch fetch, and session state
for a `--resume-session` run -- `cmd_collect`'s own pull-backs, unchanged),
record the exit code, `summary.json` and the run-log line, and reap. It
lives in `fork-sandbox-k8s.sh` (`adopt --run-dir DIR`) and is also reachable
through the short, positional top-level form `fork-sandbox adopt <run-dir>`.
It is deliberately a thin wrapper around the pre-existing `resume` verb
(the one a restarted cluster postmaster's own wake wrapper already calls to
adopt a wake it inherited -- see "The push-complete marker" in "The durable
run log" above, and `fork-sandbox-k8s-wake.sh --adopt`): past its own
checks, `adopt` *is* `resume`, so it reuses every setting `resume` already
reads back from `DIR/run.env` rather than asking the caller to repeat them,
and it works for a single-leg run and a composed (`--pipeline`/`--preset`)
run alike for the same reason `resume` already does -- `cmd_wait` and
`cmd_collect` read the run directory's own `RUNNER` marker, not anything
`adopt` or `resume` branches on.

What `adopt` adds on top of `resume`, so a caller can call it blindly on
every in-flight run it knows about, on every startup, with no
per-run-shape knowledge of its own:

- **Refuses outright on a run that is not `--k8s` at all** (no
  `network=cluster` in `run.env`) -- there is no pod to re-adopt.
- **Is a no-op, exit 0, on a run whose directory already answers for
  itself AND owes no pending reap** (`DIR/exit-code` exists and
  `DIR/.reap-pending` does not -- some earlier `wait` or `collect` already
  reached a terminal outcome *and finished reaping*, adopted or not).
  Calling `adopt` again on a run already collected must never re-run
  `collect` against a pod that collect itself already reaped. A run with
  BOTH `exit-code` and `.reap-pending` is NOT this case -- see "A reap
  `adopt` can finish" below.
- **Takes the run's driver lock first, and refuses, exit 1, while another
  process holds it.** Every driver -- `run`, `resume` and `adopt` -- holds
  an exclusive `flock` on `DIR/.driver.lock` for its whole life; `run`
  takes it just before it marks the push complete. `adopt` takes the same
  lock (waiting up to 5 seconds) before any of the checks below, so each of
  them is read under it, and a driver that finishes while `adopt` waits
  leaves `adopt` a no-op. This, not the pid, is what keeps two drivers off
  one run when they live in different pid namespaces that share the run
  directory's volume: during a Deployment rollout the old and new pods
  overlap, and the old pod's still-live driver has a pid the new pod cannot
  see. Two concurrent `adopt` calls collide on the same lock. The lock is
  released the moment its holder exits, on any path. A filesystem that
  cannot `flock` makes `adopt` refuse (a second driver cannot be ruled
  out), while `run` and `resume` warn and carry on, guarded by the pid
  alone. `status` probes the same lock, read-only: a held lock reads as
  `running`, never `orphaned`.
- **Refuses, exit 1, while a submit for this run is still pushing its
  inputs** (`run.env` has `INPUTS_PUSH_EXPECTED=true` but not yet
  `INPUTS_PUSH_COMPLETE=true`). That window can have no driver pid or lock
  recorded yet, and `resume`'s own push-incomplete cleanup would delete the
  live submit's cluster objects. `status` calls this run `starting`, not
  `orphaned`, for the same reason.
- **Refuses, exit 1, while the run's own recorded driver is still
  alive** (`k8s_client_pid`, paired with `k8s_client_pid_start` and read
  the same way `status`'s own `run_state()` does) -- *never two drivers on
  one run*. Two processes racing `wait`/`collect` against the same pod is
  exactly the hazard this rules out. The pid alone is not enough to decide
  that: `adopt` can run in a different pid namespace from the one that
  recorded `k8s_client_pid` (a consumer that runs its `--k8s` driver from
  inside its own pod, calling `adopt` again from a FRESH pod after a
  rollout, whose pid namespace resets and hands out small numbers its own
  threaded server occupies by the dozen). A stale, recorded pid can then
  land on a live, unrelated process, and a bare "is this pid alive" check
  would read that collision as "the driver is still alive" forever --
  refusing `adopt` on every call until the pod idles out its `K8S_RUN_TTL`,
  losing exactly the work this verb exists to save. `k8s_client_pid_start`
  -- the pid's own start time (`/proc/<pid>/stat`'s `starttime`, or `ps -o
  lstart` where that is unavailable), recorded alongside it by the same
  writer -- closes this: a colliding pid in a new namespace was started at
  a different, unrelated time, so requiring both to match reads it as dead
  instead. A run.env written before this field existed has no start time to
  compare and falls back to the bare pid check alone.
- **Exits non-zero on an unrecoverable run**, with the same reason
  `status --json` now reports (above), and touches the durable run log
  not at all. `resume`'s own `cmd_wait` does tell a gone or
  already-exited pod apart from a live one and exits non-zero on either
  -- but with its own wording, not this reason, and only after re-running
  the cluster wait and appending another `run_end` row to the log, every
  time. Neither is acceptable for the "call `adopt` on every startup for
  every in-flight run it knows" consumer this verb exists for, so `adopt`
  runs this same bounded, read-only probe itself, before it ever reaches
  `resume`: on an unrecoverable run it reports the reason and stops --
  but not before dropping this run's own proxy and token Secret, if
  either is still around (see "A reap `adopt` can finish" below for why
  that drop is scoped by this run's own identity rather than by name);
  on a live pod it falls through into `resume` exactly as before.

### A reap `adopt` can finish

Everything above was true the day `orphaned` and `adopt` were added, for a
driver that died *before* `collect` ever wrote `DIR/exit-code`. There is a
second, narrower gap on the other side of that write: a driver that dies
*after* `collect` decides how a run ends -- reaped outright, or kept with
its proxy and token torn down (see "the reap rule on failure" and the
zero-harvest rule above, both of which now tear credentials down
unconditionally) -- but *before* that teardown or `rm` actually runs.
Before the change described here, that window had no recovery at all: the
run reads `done`/`failed` forever, `adopt` is already a no-op by the time
`exit-code` exists, and the run's per-run proxy Pod and its token
Secret -- holding the operator's live OAuth access token -- can stay in
the cluster indefinitely.

**Every per-run object carries its own identity.** Each `submit` mints a
fresh, unique label value (`fork-sandbox/run`, a UUID) and renders it onto
every object that submit creates: the Job and its pod template, the
scripts ConfigMap, the grant NetworkPolicy (`--allow-namespace`), and, for
whichever harness(es) the run uses, the per-run proxy
Pod/Service/ConfigMap/NetworkPolicy and the token Secret. It is recorded
in `run.env` as `run_token`. Unlike `fork-sandbox/branch` -- which a
consumer that reuses one branch across many runs gives the SAME value,
object name for object name, to every run on that branch -- `fork-sandbox/
run` is unique per submit. `--dry-run` is the one exception: it creates no
run.env and no cluster object, so there is nothing for a unique identity
to ever distinguish, and it renders a fixed, UUID-shaped placeholder
instead -- keeping two otherwise-identical `--dry-run` renders
byte-for-byte reproducible, which this project's own flag-forwarding
regression tests depend on. That is what makes a *by-run-label* delete safe
in a way a by-branch delete (`rm --branch`, unchanged, still the
operator's own tool) is not: if a later run on the same branch has already
replaced these same-named objects with its own, a stale delete scoped to
the OLD run's label matches nothing live and is a safe no-op, where a
by-branch delete would take the new run down too.

**Every per-run object is also owned by the Job.** Once the Job itself
exists, `submit` patches an `ownerReference` (`batch/v1` Job, by name and
uid) onto every other per-run object above. This is the consumer's main
safety net, independent of anything below: deleting the Job alone now
garbage-collects everything else this run created, so even a path that
bypasses this script's own reap entirely still cannot orphan these
objects forever. Best-effort and silent about it beyond one warning --
submit does not fail if the patch fails, because the explicit reap below
still applies regardless.

**`collect` marks a run reap-pending before it writes `exit-code`, and the
mark says how much is owed.** Whichever of the four endings a `collect` is
about to take -- the plain `rm --branch` reap, or at least a proxy/token
teardown under `--keep`, a zero-harvest verdict, or a failed evidence
capture -- it first touches `DIR/.reap-pending`, in the run's own
directory, with the conservative value `credentials`: only the proxy and
token teardown is owed yet, because which of the four endings this
`collect` actually reaches is not known until after the branch fetch and
outbox read run. Only once it is certain to take the full `rm --branch`
ending does it rewrite the mark to `full`, immediately before starting
that `rm`. The mark is cleared only once the ending actually in progress
(the teardown, or the full `rm`) succeeds; a failure leaves it in place
for the next attempt, at whichever scope was last written. A driver
killed in the gap between the `exit-code` write and the reap it implied
leaves `DIR/exit-code` present *and* `DIR/.reap-pending` still set, at
whatever scope had been decided by the time it died -- `credentials` for
a kill anywhere before the full-`rm` ending starts (including mid-fetch,
or a crash inside `collect` itself), `full` only once that ending is
underway.

**The same self-healing applies to the two runner-dead endings outside
`collect`.** A composed (`--pipeline`, runner mode) run's `submit` and
`wait` both poll the runner pod directly and can declare it dead before
the agent ever starts -- before `collect` has any part to play. Each of
these endings writes `exit-code 2` and then reaps this run outright (by
branch, the same as `collect`'s own full `rm`), so each marks
`DIR/.reap-pending` as `full` first, for the same reason and with the
same self-healing: a driver killed between that write and the reap
finishing leaves the mark in place for `adopt` to finish.

**`fork-sandbox-status.sh` reads that combination as `orphaned`, not
`done`/`failed`.** Both `run_state()`'s plain-text answer and `--json`
(whether or not `summary.json` has already been written -- it usually
has, by this point) check for `.reap-pending` alongside a confirmed-dead
driver (the same alive-check `adopt` itself uses) before trusting
`exit-code` at face value. `--json` adds a `reason`
(`"the host-side k8s client died before it could finish removing this
run's cluster objects"`) so a polling consumer can tell this apart from an
ordinary replied/failed run, the same way it already could for the
pre-existing pod-vanished/pod-finished reasons. A run with the mark but no
confirmed-dead driver (the ordinary case: `collect` is still running)
reads exactly as it always has -- `working`, not `orphaned` -- since the
mark alone, without a dead driver, says nothing is wrong.

**`adopt` finishes exactly this reap, scoped to the run alone and to what
the mark says is owed.** On a run whose directory has both `exit-code`
and `.reap-pending`, `adopt` takes the driver lock (refusing exactly as it
does for every other case: held, un-lockable, or the driver still alive),
then reads the mark's content. `full` deletes every object carrying this
run's own `fork-sandbox/run` label -- Job, pod, Service, Secret,
ConfigMap, NetworkPolicy, all in one call. Anything else -- `credentials`,
or an older mark with no content at all -- deletes only this run's proxy
and token Secret (by run label, the same scoped helper the unrecoverable
branch below uses), leaving the Job, agent pod and scripts ConfigMap in
place: exactly what a driver killed before `collect` ever committed to the
full `rm` actually owed, so an interrupted `--keep`, a zero-harvest
verdict, or a failed evidence capture is finished the same way `collect`
itself would have finished it, not upgraded into deleting evidence nobody
asked to discard. Either way `adopt` clears the mark on success and exits
0 with a one-line message. It never falls into the unrecoverable probe or
`resume`'s own wait/collect: those exist for a run that never reached
`exit-code` at all, not this one. A run.env with no `run_token` (written
before this feature existed) is treated exactly like the already-finished
case: a no-op, exit 0, no cluster call.

**The timing caveat.** Adoption is possible only while the pod is still
alive -- `K8S_RUN_TTL` keeps ticking the whole time nobody is watching, and
once it idles out, the container exits and `kubectl exec` can no longer
reach it, the same unrecoverable state a too-late `wait`/`fetch`/`collect`
already hits (see "Getting the work back without a credential" above).
A run with a `TIMEOUT` has a harder edge too: its Job's
`activeDeadlineSeconds` (`TIMEOUT` + 600, counted from the Job's start)
covers the idle phase as well as the agent, so a pod whose agent finished
early is still stopped at that deadline even with `K8S_RUN_TTL` left to
run -- for a bare `submit` (`TIMEOUT` 3600), 70 minutes after the Job
started, whenever the agent finished. Submit with `--timeout 0` for a run
whose work must stay fetchable longer than that.
Call `adopt` again soon after whatever restarted the driver, not whenever
it is next convenient; `status`'s own `orphaned` state exists specifically
so a caller polling it knows there is still something worth adopting,
before that window closes.

**`--monitor-terminal` on an orphaned run is terminal, not a wait.**
Nothing a monitor is watching will ever turn an orphaned run into `done`
or `failed` on its own: the driver that would have called `wait` and
`collect` is gone for good, and only `adopt` -- called from wherever still
has cluster access, which may not be the machine running the monitor --
can ever finish it. Looping here would be waiting on nothing, forever,
which is exactly the silent-hang `--monitor-terminal` exists to avoid on
every other terminal state; `orphaned` ends the watch at once instead, with
a line naming the `adopt` command to run.

**`--monitor`/`--monitor-terminal` wait on a submit for as long as it
lives.** A plain `--k8s` run has no recorded driver until its submit has
pushed the pod's inputs, and getting there (proxy pod, Job, a first image
pull, a queue behind the namespace quota) can take minutes. `status` reads
such a run as `starting` while `k8s_submit_pid` is alive or its
`.submit.lock` is held, and the monitor
waits silently, without the 60-second "never started" verdict a local run
gets. A submit that died before finishing the push reads `abandoned` at
once (`--json`: `failed`), and the text says the pod gives up on its own
and names `rm --branch` for the leftovers rather than `collect`, which
`resume`/`adopt` refuse for such a run. A `run.env` from before these keys
reads `starting` until 7200 seconds after `SUBMITTED_AT`, as before.

What this does not do, by design: it does not make the driver itself
survive a restart (a daemon, a controller, an in-cluster collector would
be the way to do that, and none is built here), and it cannot recover a
run whose pod has already exited -- the clone that held the work lived
only in that pod, and nothing outside it ever had a copy.

## Getting the repository in: by push, not by clone

**This is the biggest change from the original design, and it replaces two
things at once.** The design as first written had the pod clone from a git
remote, and separately proposed `--copy-files` — a `kubectl cp` of a host path
into the pod — as the answer to files a run needs that are not in the
repository. The repository itself still arrives by push, never by clone;
getting other files in is a narrower, later mechanism — see "Getting files
in" below. **The client pushes the repository into the pod**, over the same
`kubectl exec` channel the work later returns on:

```bash
git -c protocol.ext.allow=always push \
    "ext::kubectl --context=CTX -n NS exec -i POD -- git-receive-pack /work/repo.git" \
    HEAD:refs/heads/BRANCH
```

The script's actual push also passes `-c core.hooksPath=/dev/null`, for a
reason unrelated to `protocol.ext.allow`. This push runs on the host, in the
repository the caller names on the command line — and that path is
caller-supplied, so the client has no business trusting whatever `pre-push`
hook happens to be installed there. Disabling hooks for the one invocation
is what keeps a repo the script was merely pointed at from running its own
code inside the client.

The left side of that refspec is `HEAD` by default, which is what the
branch starts at and (under `--review-loop`) the base the review leg
measures against. `submit` and `run` also take `--checkout REF`, which
names any other commit the origin repo knows: the ref is resolved in the
origin repo before the Job or proxy Pod exists (an unresolvable ref is
refused with nothing created), and it is the resolved sha — not the ref
name -- that goes on the left side of the colon, so the ref cannot move
between the check and the push, and the push line on stderr reports the
exact revision. Under `--review-loop`, the review base is that same sha,
so the pushed branch and the base are the same revision, always.

Only `refs/heads/BRANCH` is pushed into the bare repo by default, so its
default HEAD dangles; the entrypoint points the bare repo's HEAD at that
pushed branch before cloning, so the clone lands directly on it instead of
warning about a nonexistent ref.

`submit` and `run` (and `fork-sandbox.sh --k8s`, which forwards it) also
take a repeatable `--extra-ref NAME=SHA`, which adds one refspec,
`SHA:refs/heads/NAME`, to that same push. `NAME` must match
`^[a-z][a-z0-9-]{0,30}$`, may not be the run's own branch or repeat, and
`SHA` must be a full hex sha of a commit in the origin repo; all of it is
checked before anything is created. The names and shas reach the pod as the
`EXTRA_REFS` env var, and after the clone the entrypoint creates a LOCAL
branch `NAME` at `origin/NAME` (verifying its sha), leaving `BRANCH` checked
out. Only `BRANCH` is fetched back. The postmaster uses this to give a
review thread's author seat the human's pushed commit as `upstream` (see
"Upstream moved" in [docs/agent-mail.md](agent-mail.md)); no preset key sets
it.

The fetch carries the same flag for a different reason. It writes straight
into `refs/heads/BRANCH` in the caller's real repository rather than into a
remote-tracking ref, and `githooks(5)` documents `reference-transaction` as
firing on any git command that updates refs — fetch included — so the same
untrusted repository could run a hook there too. Both invocations scope the
flag with git's own `-c`, exactly like `protocol.ext.allow=always` above:
never set globally, and never active for longer than the one command that
needs it.

The pod's entrypoint runs `git init --bare /work/repo.git` before anything
else, so there is somewhere for this to land; once the push completes, the
client writes a sentinel and the pod clones its own bare repo, checks out the
branch, and proceeds.

**On a composed (`--run-dir`) pod, the clone target already exists, and
cloning into it needs an exemption first.** `/work/clone` there is its own
dedicated `emptyDir` volume (see "A leg cannot write the runner's own
state" below), mounted before the entrypoint ever runs -- its directory
already exists, owned by whoever created the volume (the kubelet, as
root), group-writable by the pod's `fsGroup` but not owned by this
container's uid. git's own ownership check (the fix for CVE-2022-24765)
refuses to operate on a directory it does not consider safely owned by
the running uid -- `fatal: detected dubious ownership` -- which is exactly
what a real cluster run hit: the entrypoint's `git clone` failed outright,
before the pod ever ran a leg. The fix is the one the error message's own
suggested command performs: `git config --global --add safe.directory`,
naming `/work/repo.git` and `/work/clone` by their exact paths (never a
wildcard), run by the entrypoint before the clone and by
`fork-sandbox-k8s-leg-loop.sh` before its first request -- each container
has its own `$HOME`, so each sets it up once, for itself. This is a
statement about *ownership* only; it trusts nothing about what either
directory *contains* -- hooks, filters and attributes all still apply
exactly as before. The legacy single-container pod shape never hits this:
there, `/work/clone` is a plain subdirectory the entrypoint creates itself
under the shared `/work` volume, so it is already owned by this uid by
construction, and the exemption is a no-op for it.

Three things follow, and all three are improvements over the original plan:

- **It resolves open question 3 outright.** The original design could not run
  against a repository with no reachable remote, and called that "a real
  capability loss." A pushed repository needs no remote at all — the commit
  the run starts from, `HEAD` in the client's working tree unless
  `--checkout` names another, becomes the pod's starting point, exactly as
  a local sandboxed run's `git clone --shared` does.
- **No git credential exists anywhere in this system.** The original plan's
  pod dialed out to a remote to clone, which means naming a remote and
  usually authenticating to it. A pod that only ever receives a push
  authenticates nothing and reaches nothing to clone from.
- **Egress can stay sealed.** Nothing in the repository-arrival path needs the
  pod to reach a git host, so the only two things it can reach at all are DNS
  and the model proxy — see "Egress is sealed" below.

The pod still never pushes anywhere; the direction is client-to-pod on the way
in, pod-to-nothing on the way out. The property that the sandbox holds no
write credential is unchanged — see "Credentials" above.

## Every run is gated, and the gate is an initContainer

**The design as first written said "a run with no `--copy-files` has no gate
at all."** That is no longer true, and the reason is the change above: since
the repository itself now arrives through the same gated push-and-sentinel
channel `--copy-files` was going to use, every run has exactly one input path
and it is always gated. This is simpler than the original plan, not more
complex — there is no longer a code path for "ungated," so there is nothing
to get wrong by choosing it. The handoff prompt travels the same way, as a
ConfigMap-mounted file the entrypoint reads on pi's stdin, so it needs no gate
of its own: it is present before the container starts, the same way small,
always-present data is for any pod.

The sentinel is the same shape the local flow's other gates use: the client
writes `/work/.inputs-complete` **after** the push finishes, the entrypoint
polls for exactly that file with a deadline, and expiry is a failure — a
client that died mid-push must not become an agent running with a
half-received repository.

`--copy-files` itself — a general mechanism for handing a run anything else,
rather than the one directory `--context-ro` pushes — is not built in v1.
See "Getting files in" below.

**The operator inbox breaks the "every input is gated" claim above, and it
should say so rather than quietly stop being true.**
`scripts/fork-sandbox-k8s.sh say` writes an addendum into a running pod over
`kubectl exec`, and it does so **after** the agent has already started — an
addendum can land seconds or hours after `/work/.inputs-complete` was
written, so it is not, and cannot be, covered by a before-start sentinel the
way the repository and the handoff are. This is a real difference from the
gating story above, not a rounding error.

It is still safe, for the reasoning `fork-sandbox-say.sh`'s own header
already gives for the local case, carried across unchanged: whoever can
write an addendum must already be able to `kubectl exec` into the pod — the
same capability `submit` uses to push the repository in and `fetch` uses to
pull the branch back out. `say` grants no access that submitting a run did
not already grant. And an addendum is not a new kind of authority reaching
the pod; it is the same authority as the handoff, delivered later — the
person writing it is the same person who authored the run's entire prompt to
begin with. See "The operator inbox: reaching a pod after it starts" below
for the mechanism.

## The operator inbox: reaching a pod after it starts

Every other input to a pod is gated before the agent ever starts — see
above. An addendum cannot be gated that way, because by definition it
arrives after the agent is already running. `scripts/fork-sandbox-k8s.sh
say` is the client:

```
fork-sandbox-k8s.sh say --branch my-branch "keep going, but skip the tests"
fork-sandbox-k8s.sh say --branch my-branch -        # read the text from stdin
```

It resolves the pod the same way `fetch` does — from `--branch`, via the
Job's `job-name` label — and writes through the same `kubectl exec` channel
`submit` and `fetch` already use: no new access, no new credential, nothing
this project did not already trust in the client-to-pod direction. The write
lands in `/work/inbox` inside the pod, a sibling of `/work/clone` and never
a descendant of it, so `fork-sandbox-k8s-entrypoint.sh`'s `git add -A` at
run end — scoped to the clone it runs in — can never sweep an addendum into
a commit. As with the local inbox, the file name is always generated
(`<epoch>-<nn>.md`), never taken from an argument, which is what keeps this
from being an arbitrary-file-write primitive; the search for a free name and
the write both run as one command inside the pod, over one `kubectl exec
-i`, so the final rename is atomic on one filesystem the same way the local
script's is.

`fork-sandbox-say.sh` itself is not taught to reach into a pod. It is
blanket-approved specifically because its write is a bounded one — one
structurally constrained host directory, a filename it generates itself —
and `kubectl exec` would replace that argument with a far larger one, for
which the same blanket approval would no longer be justified. Two commands
at a slightly higher price than one is the trade this makes on purpose.

One property is honestly different from the local inbox, and the pod's
prompt says so rather than pretending otherwise. Locally, `<run-dir>/inbox`
is bind-mounted into the sandbox read-only, so "never write to it" is an
enforced fact the agent cannot violate even if it tried. In a pod,
`kubectl exec` runs in the agent's own container and mount namespace — the
same one `fork-sandbox-k8s-entrypoint.sh` already writes `/work/clone` and
its sentinels from — so there is no mount boundary that could make
`/work/inbox` read-only without also blocking the write this feature
depends on. A sidecar holding the write path instead of the agent's own
container would work, but is disproportionate machinery for one small
directory. So the pod's preamble tells the agent the directory is writable
and instructs it not to write there anyway, instead of asserting an
enforcement that does not actually exist — see `fs_emit_prompt_preamble` in
`scripts/fork-sandbox-lib.sh`.

Delivery depends on which harness the coding leg runs. `--harness pi` gets
the hookless contract every non-`claude` harness gets from
`fs_emit_prompt_preamble`: pi has no hook system, so the pod's prompt tells
the agent to read the inbox itself — on a tool-call floor, around long
commands, before each commit, and before its final report. `--harness
claude` gets the same hook a local claude run does:
`scripts/fork-sandbox-inbox-hook.sh` ships in the per-run ConfigMap, the
entrypoint installs it at `/work/inbox/.inbox-hook.sh` (mode 755 — the
ConfigMap mount itself is read-only 0644) and wires it into `PostToolUse`
and `Stop` via a `--settings` file built with the same `jq` shape
`fork-sandbox.sh` uses locally, so an addendum is delivered on the next
tool call and blocks a `Stop` while unread — no self-polling required. The
preamble that tells the agent about the inbox is rendered with harness
`claude` for a claude coding leg (`fs_emit_prompt_preamble`'s harness
argument), so the hookless "read it yourself" text above is not shown to a
harness that already has the hook.

**A real gap, not yet closed: there is no cluster equivalent of
`fork-sandbox-status.sh`'s addendum count.** The local status script reads a
host run directory to report how many addenda a run has received; a cluster
run has no host run directory, so an operator who calls `say` today has no
way to confirm what has already been sent short of the pod's own eventual
commit or final report. Worth its own round, not solved here.

**`--harness claude` also carries the commit guard.** A second Stop hook,
`scripts/fork-sandbox-stop-guard.sh`, ships in the ConfigMap the same way
the inbox hook does (a fourth `--harness claude`-only key, `stop-guard.sh`)
and the entrypoint installs it at `/work/inbox/.stop-guard.sh`, writes its
config (`/work/inbox/.stop-guard-config`, naming the pod's own clone), and
registers it on `Stop` in `inbox-settings.json`. It behaves exactly as on
a local editing claude leg (see `docs/sandbox-quickstart.md`). The pod's one
claude leg is always the coding leg -- the review loop above always runs
`pi`, regardless of `--harness` -- so `inbox-settings.json` always carries
the guard, with no read-only counterpart to pick between the way the local
launcher has. Its refusal count starts from zero on every attempt,
including a transient-error retry.

## The cluster review loop

`fork-sandbox-k8s.sh submit`/`run --review-loop N` is the cluster analogue
of `fork-sandbox.sh`'s own local `--review-loop`: after the coding leg, run
a fresh session to review the branch and, on findings, a fresh session to
fix them, repeating until the review approves, a fix leg makes no further
progress, or `N` iterations have run.

**The loop runs POD-SIDE; its prompts are generated HOST-SIDE.** The two
have to split that way for different reasons. The loop has to run inside
the pod because the pod owns the clone — running each review/fix leg
anywhere else would cost a `kubectl exec` round trip per leg, on top of the
push/fetch round trips submit and fetch already pay. The prompts have to be
generated on the host because that is the only place the whole design
already funnels prompt composition through: `fs_emit_review_prompt_body` /
`fs_emit_fix_prompt_body` in `fork-sandbox-lib.sh` are the exact functions
`fork-sandbox.sh`'s own local loop calls, and `fork-sandbox-k8s.sh` calls
the same two functions to render `review-prompt.md` and
`fix-prompt-header.md` into the per-run ConfigMap, right beside `handoff.md`.
The pod's own script, `fork-sandbox-k8s-review-loop.sh`, composes no prompt
text of its own — its only prompt-related job is concatenating the
host-rendered fix header to a verdict before handing the result to the fix
leg. This is the one property this design exists to hold: a second copy of
the prompt text would be exactly the kind of thing that drifts unnoticed
from the local wording it is supposed to match.

Unlike the local loop's prompts, which layer a machine-local overlay
(`--prompts-dir`) between the preamble and the body, the cluster path's
review and fix prompts render with no overlay at all: `--prompts-dir` is
refused outright with `--k8s` (see its refusal in `fork-sandbox.sh`'s own
header), so there is nothing to layer onto them. They are preamble, then
body, exactly as the local loop's own prompts render when no overlay is
configured.

The review leg's method — the `code-review-portable` skill — arrives the
same way the two prompts do: read from this repo's own `skills/`
directory (never `~/.claude/skills/`, which is a symlink into this repo on
a machine that has run `install.sh` and would not exist on a fresh
checkout or a CI runner), rendered as a flat ConfigMap key
(`code-review-portable-skill.md`, since a ConfigMap key cannot contain
`/`), and staged by the entrypoint at the path the review prompt names —
`/work/skills/code-review-portable/SKILL.md` — before the coding leg even
starts. `/work/skills` is a sibling of `/work/clone`, never a descendant,
the same structural reason `/work/inbox` is a sibling: the entrypoint's
`git add -A` safety net is scoped to the clone it runs in, so nothing
outside it can ever be swept into a commit.

The cluster path ships no skills beyond that one. `--kit-skill` is refused
with `--k8s`. A machine agent kit (`AGENT_KIT_SKILLS` in `kit.env`) does not
fail a cluster run: the launcher prints one `NOTICE:` line naming the skills
the run will not have, and goes on.

The loop's outcome lands in the pod at `/work/review-loop.json`, written
after every leg rather than only at the end, so a pod killed mid-loop still
leaves behind the iterations it finished — the same discipline the local
loop's own `review-loop.json` follows. It is a trimmed version of the local
file: no `review_model`, no cost or usage fields, because there is no cost
accounting on the cluster path at all yet, and inventing empty keys for
numbers nobody is computing would imply there is. `commits_added` **is**
filled in during the loop here, unlike locally — the pod owns the clone
directly, so `git rev-list --count` needs no fetch to run against.

`coding_exit_code` carries the coding leg's own exit status, recorded but
never dispositive: whether the branch holds commits decides whether the
loop runs at all, not whether that leg exited zero. A non-zero exit still
gets the branch reviewed — the review prompt is told the session may be
incomplete — with `coding_exit_code` there for a reader to see that it
happened; only a branch with no commits past `BASE_SHA`, or one this pod
cannot read at all, skips.

`fork-sandbox-k8s.sh run` reads `/work/review-loop.json` back and prints a
summary before fetching the branch, because of a constraint the local run
does not have: **the container's own exit code always stays the CODING
leg's**, never the review loop's, even when a loop ran and even if it ended
in `harness-error`. This mirrors the local loop exactly — `fork-sandbox.sh`
never reassigns `rc` after the implement leg either, and the loop's outcome
travels in `review-loop.json` instead of the exit code there too — but on
the cluster path, unlike locally, `run`'s own exit code is the only thing
an unattended caller (a CI job, say) sees automatically. So `run` reading
the JSON back and printing an unmissable summary when the loop ended in
`cap` or `no-progress` with findings still open is not a nicety; it is the
one place a `--review-loop` run on this path can report a review that never
approved, given that the exit code cannot.

**This loop runs pi only.** The pod's `~/.pi/agent/models.json` lists
every distinct id among `MODEL` and `REVIEW_MODEL`
(`fork-sandbox-k8s-entrypoint.sh`'s `jq` block dedupes them), so both the
coding leg's model and the review leg's resolve without a second provider
entry. On `--harness pi`, `--review-model` is optional: a `--review-loop`
with none falls back to the coding leg's own `MODEL`. On `--harness
claude`, this loop is reached only by naming `--review-harness pi` with a
review model (the combined `pi/<id>` form or `--review-model`). That name
routes the id to the pi/OpenRouter table but validates nothing about it,
so a claude name such as `--review-model opus` given there fails pod-side,
on the first review leg.

**A claude review leg runs through the composed walker instead.** `--k8s
--harness claude --review-loop N` with any other review harness — none
given (it defaults to the implement harness, as locally), `claude`,
`claude/<model>` or `codex` — is translated at launch into a composed
pipeline: a claude code step on `--model`, a review step on the review
seat with loop cap N, and fix legs on the code seat. `--maintainer-loop`
with `--maintainer-model` (and optionally `--maintainer-harness`) adds a
maintain step the same way. From there it runs exactly as the matching
`--pipeline` would; see "Composed pipelines on `--k8s`" below. `--effort`
lands on the code seat, as locally. `--refresh-at` and `--refresh-max` are
refused there, since a composed `--k8s` run has no context refresh, so
lean on the model's own window. A legacy-shaped `--preset`/`--pipeline`
whose review step is not pi (`--pipeline csonnet-rsonnet`, say) goes the
same way. Flags cannot add a claude review loop or a maintainer loop on
top of a preset that lacks one; put the step in the preset instead.

    fork-sandbox run --k8s --harness claude --model opus \
        --review-model opus --review-loop 1 <repo> <handoff>

## Composed pipelines on `--k8s`

`fork-sandbox run --preset X --k8s` (or `--pipeline SPEC --k8s`), for a
preset or pipeline spec that is *composed* — more than the fixed
code/review/maintain skeleton the flags above describe — runs through one
pod and one shared walker, `fork-sandbox-runner.sh`: the same script, the
same body, that a local composed run executes. There is no second
implementation of the walk here, and no cluster-specific review loop for
this shape — that is what "The cluster review loop" above is, and it stays
a separate, `--review-loop`-only path.

**Per-run caller inputs.** `--review-brief`, `--wake-reply` and
`--finalize-script` each send even a legacy-shaped spec down this path
(the older single-leg cluster path renders its prompts in the pod and has
no runner to carry them). Nothing new is forwarded to
`fork-sandbox-k8s.sh`: the brief is rendered into the review prompts on
the host, and `review-brief.md` and `finalize.sh` ride in the pushed run
directory. The finalize step runs in the leg container, relayed like
every leg, and its own checks (tree identity, descent) are relayed the
same way. Collect pulls `finalize.log` back and merges the pod summary's
`finalize` record (its `stderr_line` included: the script's stderr comes
back through the relay like any leg's) into the host's `summary.json`.
`--cover-only` rides in `run.sh` too (`base_sha` is the held wake's base,
`cover_only_start` the checked-out head), and its guard runs in the pod
before finalize, the tree check relayed to the leg container.

**What runs.** The launcher (`fork-sandbox.sh`) does everything a local run
does to turn a preset into a run directory — compile the step spine,
resolve every seat's harness/model, render every step's and fix seat's
prompt, write `pipeline.json`, stage the inbox hooks and settings — and
then, instead of cloning the project, starting tmux and executing
`run.sh` itself, it stages one more thing beside it (a copy of
`fork-sandbox-lib.sh`, `fork-sandbox-refresh.sh`, `fork-sandbox-format.sh`
and `fork-sandbox-k8s-leg.sh` — everything `run.sh` sources or execs, since
the pod mounts only the run directory, never this host's own install) and
hands the whole directory to `fork-sandbox-k8s.sh run --run-dir DIR`
instead. **No host-side clone is ever made, no tmux session is started,
and `run.sh` is never executed on the host** — the pod is the only place
it runs. `--dry-run` stops before any of this: it prints the composed
listing it always does, plus one `k8s_step_<N>=` line per step (and a
`_fix` line for a step with a fix seat) naming every seat's action,
harness and model, and exits 0 having staged nothing and called
`fork-sandbox-k8s.sh` not at all.

Pod-side, the entrypoint's `RUN_DIR` mode installs the claude credential
and synthesizes `~/.pi/agent/models.json` for every distinct pi model
`pipeline.json` names (one proxy-model entry per id, the composed
counterpart of the single-seat path's own model synthesis above), then
simply runs `bash "$RUN_DIR/run.sh"` with the clone as its cwd. Every leg
`run.sh` dispatches execs `fork-sandbox-k8s-leg.sh --harness H --model M
--clone DIR -- [extras]` — the pod's counterpart of `claude-sandboxed`/
`pi-sandboxed`, a thin, unconfined translation into the harness's own argv
(no bubblewrap layer: the pod's own confinement, NetworkPolicy and no
outbound route but the proxy, already does what bwrap does locally) that
`exec`s into it so the exit code and stdio are the harness's own.

**What collect lands.** `fork-sandbox-k8s.sh collect --run-dir DIR`
recognizes a `RUNNER=1` run (the marker `submit` wrote) and, on top of its
ordinary outbox/branch pull, tars the pod's whole run directory back --
but the pod's copy sits on a shared `emptyDir` every leg can write, so
only a fixed allowlist of names ever lands: `progress.json`, every
`step-<N>-loop.json`, `review-loop.json`/`maintainer-loop.json`/
`tidy.json`, `summary.txt`, `sandbox.log`, `plan.md`, `uncommitted.patch`
(below), the per-leg `events*.jsonl` files and verdict `.md` files --
fork-sandbox-status.sh's own `resolve_run_file` allowlist, minus every
name the host already owns and writes itself (`run.env`, `pid`,
`exit-code`, `handoff.md`, `pipeline.json`, `run.sh`, `scripts/`,
`inbox/`). Each candidate must be a regular file under a size cap. Two
host-owned fields are merged in by exception, never by blind copy:
`run.env`'s `cost=`/`model=`/`outbox_bytes=`/`outbox_max_bytes=` (the
four fields the runner rewrites in place, each individually validated and
spliced in, never the whole file), and `summary.json`, read into memory
and merged into the client's own write -- requiring exactly one JSON
object from the pod (not two concatenated documents, which would let a
planted second document completely displace the client's own fields) and
taking only an allowlist of pod-only keys (cost, usage, retries, the
uncommitted-work fields, the tidy leg's own record) from it. Every host-
known fact -- branch, origin repo, commits, exit code, the run directory
and clone paths, timing, session identity -- always comes from the
client's own write, never the pod's. A composed `--k8s` run therefore
leaves the same shape of artifacts in the host run directory a local
composed run would, down to the file names, without trusting the pod for
anything the host already knows on its own.

**Uncommitted work is never committed here, matching local, not the
fixed-skeleton shape -- but it is recoverable.** The entrypoint's
`RUN_DIR` arm never calls `commit_uncommitted_work` -- `run.sh` itself
already runs its own end-of-run uncommitted-work check (the same one a
local run runs, against the clone directly rather than through a sandbox
backend), and that check only records what it finds, the same as local,
never commits it (see "The durable run log" above for why the fixed-
skeleton shape's own sweep does not generalize here). On a composed pod,
the check's own `git status`/`add`/`diff`/`reset` run in the LEG
container, relayed over the same `fs_run_leg_split` request/response
protocol every other leg already uses, never directly in the `agent`
container -- see "A leg cannot write the runner's own state" above for
why. A claude leg that
ends its own turn normally is still caught first by the stop-guard hook
(installed whenever any composed seat is claude, the same as locally),
which refuses to let the turn end with uncommitted work. What has no such
hook is a leg whose process is killed or crashes mid-edit: locally the
clone is a host directory that outlives the run, so the work just sits
there; in a pod, the clone lives only in the pod's own `emptyDir`, which
goes away with the pod. So when the check finds anything uncommitted,
`run.sh` also stages it (tracked and untracked files alike, binary-safe)
and saves it as `uncommitted.patch` in the run directory, without ever
running `git commit` -- the same "check and record, never commit"
discipline, just with the one extra step a pod's ephemeral filesystem
needs that a host directory does not. `collect` brings the patch back as
one of the allowlisted artifacts above, and `summary.json`'s
`uncommitted_patch` key records whether one exists, so a reader does not
have to stat the run directory separately to find out.

**What is refused, by name, before anything is staged:**

- A step or fix seat with `network: sealed`, or the `pi-local` alias — a
  cluster pod still reaches the in-cluster model proxy, so a sealed claim
  would be false there; cluster isolation is enforced by NetworkPolicy
  instead, an axis this key does not cover.
- A claude seat with no model, or a pi seat with no model — the pod has no
  per-seat model discovery for a composed run (unlike the legacy
  `--endpoint` shape's own discovery), so every seat needs an explicit
  model.
- `--review-only`, a read-only pipeline, and the universal `--k8s` flag
  refusals (`--claude-args`/`--pi-args`/`--codex-args`,
  `--prompts-dir`, `--kit-skill`, `--sandbox-args`, `--network sealed`,
  the refresh-chain flags) — unchanged from the fixed-skeleton shapes
  above.
- `--session-state` (and `--resume-session`/`--session-id` with it) is
  refused only when step 1 is not a code step on a `claude` seat, or
  when the pipeline has no code step at all -- see "Getting
  files in: --session-state, --resume-session, --session-id" below,
  which now covers a composed run too, not just the fixed-skeleton
  shapes.

**The tidy-history leg never runs in a pod, and is recorded as skipped,
not refused.** A preset that ends in an approving maintain step — the
shape this whole feature exists to run on `--k8s` — is tidy-eligible
locally, but a pod's own run never fetches back to the host (the clone
lives only in the pod's own `emptyDir`), and the tidy leg's verification
and publish (`fs_tidy_verify`/`fs_tidy_publish`) are host-side only, run
against `origin_repo`, a path with no meaning inside the pod. Rather than
refuse the one shape this feature is for, `summary.txt`/`summary.json`
record `tidy: skipped (a --k8s pod run does not fetch back; the
tidy-history leg's verification and publish are host-side only)`, and the
pod never reaches the tidy leg at all. No rewrite is ever published from a
cluster run.

**A leg cannot write the runner's own state.** The walker
(`fork-sandbox-runner.sh`, run through `fork-sandbox-k8s-entrypoint.sh`'s
`RUN_DIR` arm) and every leg it starts used to share one container, one
uid and one writable run directory -- which meant a leg could rewrite
`run.sh`, `pipeline.json`, a later step's prompt or the inbox settings,
and so skip or forge a later step's verdict. A composed `--k8s` run's pod
now splits across two containers instead, so the thing that cannot be
trusted (a leg: an AI agent running arbitrary commands) and the thing that
decides what runs next and what the run reports are never the same
process tree:

- **The `agent` container** is the walker -- the same container name and
  the same `fork-sandbox-k8s-entrypoint.sh` entrypoint a single-leg pod
  already uses, so every `kubectl exec`/`logs`/`get` this project's own
  client makes against a running pod keeps working unchanged regardless
  of which shape the pod turns out to be. It mounts the run directory
  (`run.sh`, `pipeline.json`, `progress.json`, every step's prompt, the
  settings/hooks/stop-guard a later leg runs under) **read-write**, and
  never executes a leg's own harness invocation itself.
- **The `leg` container**, started by `fork-sandbox-k8s-leg-loop.sh`,
  mounts the exact same run-directory volume **read-only**. Nothing a leg
  does -- however it tries -- can write any file under it, because the
  mount itself refuses the write at the kernel level before either
  container's own code runs; there is no code path to get wrong by
  choosing it, the way there was when both ran in one container.

The two containers trade exactly one thing over this split: a leg's own
command, and its own output. `fork-sandbox-runner.sh`'s `fs_run_leg_split`
(the pod-side body of `fs_run_lock_closed`, the one function every leg
invocation in this file already ran through) writes a request --
argv, stdin and a fresh random token, nothing else -- under the run
directory, which only the `agent` container can do; `fork-sandbox-k8s-
leg-loop.sh` runs exactly that command and writes the response -- its
stdout, stderr and exit code -- to a dedicated hand-off directory, mounted
read-write in the `leg` container and read-only in the `agent`'s, so a leg
can hand back its own output and nothing else's. The hand-off directory
is one volume, not one per request, so without the token a leg could
`mkdir`/`touch` a forged "done" for the NEXT request number -- predictable,
being this one's own number plus one -- before that request's real leg
had even started; the response lives at `<n>-<token>`, and the token for
request *n+1* does not exist anywhere a leg can read until the `agent`
container issues that request, which only happens once request *n*'s own
leg is confirmed dead (see the sweep below). Nothing about *what* a leg
may legitimately produce changed: it still commits to the clone (now its
own dedicated volume, read-write in both containers -- legitimate work,
not state this split exists to protect) and still writes its verdict into
the clone's `.git/` the same way it always has; `fork-sandbox-runner.sh`
still reads that file itself, unchanged, because by the time it does, the
`leg` container has confirmed (see below) that nothing which could still
write it is running.

**The `agent` container never executes anything a leg could have
planted.** The clone is leg-writable, so a leg can leave behind a
`.git/hooks/post-index-change` hook, or a `filter.<name>.clean` entry in
`.git/config` plus a matching `.gitattributes` line -- either fires on a
plain `git status` with nothing uncommitted, and no `-c` switch disables
an attribute-driven filter (confirmed by experiment, against a real
clone). The run-end uncommitted-work check's own `git
status`/`add`/`diff`/`reset` is therefore relayed through
`fs_run_leg_split`, the same request/response protocol every other leg
already uses, rather than run directly in the `agent` container -- the
one container that holds real, trusted run-directory state. It runs in
the `leg` container instead -- read-only run directory, swept after
every request, exactly like any other leg's work -- so a leg-planted
hook or filter that fires on it does so somewhere that holds nothing the
run trusts. Its reply (the status text, and the patch when there is
uncommitted work to save) is read back the same way a leg's own
stdout/stderr already is: refused outright unless it is a plain regular
file (closing a FIFO-or-symlink substitution a leg could otherwise leave
in the hand-off directory -- see "A tampered hand-off file fails the
leg, not the pod" below), bounded in size and time, and never parsed as
anything but text. No `-c core.fsmonitor=`/`core.hooksPath=` is attempted
here, deliberately: the fix is to make it not matter where a leg-planted
hook or filter runs, not to chase which `-c` switch suppresses the next
one.
- What the `agent` container DOES still do with the clone directly: read
  its branch head over `git ls-remote` (`clone_branch_head`) and fetch
  from it (both outside any pod shape's `fetch_back`, and both going
  through the same upload-pack transport the host's own `fetch` uses) --
  neither reads a blob, so neither a hook nor a filter runs on either
  path (confirmed by experiment). It also still calls `git config --global
  --add safe.directory` once, at startup, naming the clone's own path
  literally (see "Getting the repository in: by push, not by clone"
  above) -- a statement about *ownership*, which git's own CVE-2022-24765
  check is unrelated to hooks, filters or attributes, and trusts nothing
  about what the clone contains.
- What it does NOT do: run `status`, `add`, `diff`, `reset`, `commit`, or
  any other porcelain or plumbing command that would read the clone's
  config, hooks or attributes, against the clone, in the composed shape.
  (The legacy single-container pod shape, which never gained this split,
  still runs the uncommitted check directly, with only `core.fsmonitor=`/
  `--no-ext-diff` disabled on the command line -- an accepted, advisory-
  only limitation of that older shape, not this one; see "The legacy
  cluster review loop" below.)

**A tampered hand-off file fails the leg, not the pod.** The sweep below
undoes a leftover PROCESS; it does nothing about a leftover FILE. A leg
can see the whole hand-off volume while it runs, and before it exits it
can replace its own `stdout` or `stderr` with a FIFO or a symlink -- a
filesystem change the sweep cannot touch. An unbounded `cat` of a FIFO
with no writer left blocks forever: the run would never report approved,
but the pod would hang until `K8S_RUN_TTL`/the Job deadline instead of
failing within it. `fs_run_leg_split` -- the same function that reads a
leg's `rc`, `stdout` and `stderr` back, including the uncommitted-work
check's relayed status/patch above -- refuses outright, writing nothing,
unless each is a plain regular file (`fs_leg_handoff_read`), and reads
whatever passes that check bounded in both size
(`FORK_SANDBOX_LEG_OUTPUT_MAX_BYTES`, default 16 MiB) and time
(`FORK_SANDBOX_LEG_OUTPUT_TIMEOUT`, default 20s). No race against the leg
itself is possible here: this only runs once both `done` exists and
`$RUN_DIR/.leg-req/lock` (see "`done` alone proves nothing..." below) is
confirmed free, which the `leg` container's own sweep and `rc`/`done`
write (below) only let happen once every process that leg could have
started is already confirmed dead -- so nothing is left alive to swap
the file back between the type check and the read.

**A leftover process cannot reach the next leg.** `fork-sandbox-k8s-leg-
loop.sh` is the `leg` container's own command, so it is PID 1 of that
container's pid namespace. After a leg's own process exits -- however it
exits, including ignoring `SIGTERM` -- the loop sends `SIGKILL` to every
other process it can still reach (`kill -KILL -1`), which on Linux is
every process left in that pid namespace, full stop: a leg that called
`setsid(2)` to leave its process group, or that double-forked so its
parent could exit without it, is still a process in that same pid
namespace and still cannot block, ignore or catch `SIGKILL`. The one
escape this would not close -- the leg creating its own nested pid
namespace to hide a process from the sweep -- needs `CAP_SYS_ADMIN` for
`unshare(CLONE_NEWPID)`, and this pod's `securityContext` already drops
every capability (see "The agent pod" below), so the syscall itself
fails before the hiding place can exist. This sweep runs once per leg,
strictly after that leg's own process exits and strictly before the loop
releases `$RUN_DIR/.leg-req/lock` (below) -- which, not `done`, is what
makes this true for the NEXT leg too: the `agent` container never issues
request `n+1` until it has confirmed request `n`'s lock is free, so
nothing request `n`'s own leg started can still be alive to read request
`n+1`'s token once it appears.

**`done` alone proves nothing; `$RUN_DIR/.leg-req/lock` is what the
`agent` container actually trusts.** The whole hand-off volume is
leg-writable, not scoped per-request (the same kernel-mount limit the
token above exists to work around), so a leg can write its own
`<n>-<token>/done` (and `rc`, `stdout`) itself, at any time, including
long before its real process exits -- a plain existence check on `done`
would let that leg tell the `agent` container the false "leg `n` is done
and dead" while the real process, or anything it started, keeps running.
Closing this needs a signal a leg cannot produce. `$RUN_DIR/.leg-req/
lock` is one: a single file for the whole run, created empty by the
`agent` container before the first request is ever issued.
`fork-sandbox-k8s-leg-loop.sh` opens it -- read-only, like the rest of
`$RUN_DIR` in this container, which is enough, because `flock`'s
exclusive lock does not require the fd to be opened for writing -- and
holds `flock -x` on it from strictly before it spawns a leg's own
process until strictly after that leg's sweep and its own `rc`/`done`
write are both done. `fs_run_leg_split`'s own wait is for `done` to
exist AND for a non-blocking `flock -n` on its own fd to the same file to
succeed, in that order (so it never even attempts the lock before a
request has been picked up), releasing the lock again the moment both
hold. A leg can forge `done`'s content at will, but it cannot make the
loop's exclusive hold let go early, and it cannot unlink or replace the
lock file to start over on a fresh, unlocked inode -- the mount is
read-only -- so a forged `done` written while the real leg, or anything
it left behind, might still be running is simply ignored: the `agent`
container keeps waiting until the lock is actually free, at which point
the loop has already overwritten `rc` and `done` with the genuine values
anyway. This needs no new uid or capability: the loop and the leg it
spawns still share one uid and one hand-off volume, exactly as "The
agent pod" below describes -- the lock file is just another file under
that same read-only-to-the-leg mount, like the token before it.

**The `leg` container's own loop ends when the runner does.** The `agent`
container touches `$RUN_DIR/.leg-shutdown` from an `EXIT` trap, so it
fires on every way the runner's own `run.sh` can end -- success, failure,
a stop request or an error nobody anticipated -- not just the happy path;
`fork-sandbox-k8s-leg-loop.sh` checks for that file every time it is
waiting for the next request, and exits once it sees it. Without this,
the `leg` container polls `$RUN_DIR/.leg-req` forever once the `agent`
container is gone, and a Job with two containers only reaches `Complete`
once both have exited -- so a composed run would occupy cluster
resources indefinitely after a successful fetch and `K8S_RUN_TTL` had
both already passed.

**Tampering fails closed.** `fs_run_leg_split` waits for the `leg`
container's response with a deadline
(`FORK_SANDBOX_LEG_TIMEOUT`, default 6 hours); if the `leg` container
never answers -- killed, wedged, or simply gone -- the leg is treated as
failed, the same outcome a leg that exited non-zero already produces, and
the walker's own existing "a leg that failed ends the loop as a harness
error" handling takes it from there. Killing or wedging the walker itself
(the `agent` container) stops the run from progressing at all: no
request is ever written, so the `leg` container has nothing to run, and
no approving verdict can be reported for a run that never reached the
step it would have come from. Either way, nothing on the path to a
reported verdict can be forced into reporting an approval the run never
earned.

**What reaches the host is still bounded independently of all of this:**
`collect` takes only the allowlisted artifacts above, and the branch
arrives as git objects, exactly as before this split existed.

**The clone, leg-handoff, leg-home (the leg container's `$HOME`) and the
leg container's own `/tmp` volumes all carry a `sizeLimit`,
`K8S_LEG_VOLUME_SIZE_LIMIT` in `k8s.env` (a Kubernetes quantity, e.g.
`8Gi`; default `8Gi`).** A leg could otherwise fill the node's ephemeral
storage on purpose and get the pod evicted for free; capping these four
means it instead hits ITS OWN cap and the pod is evicted for exactly the
volume the leg itself filled -- the run still fails closed (no
`.run-complete`, so `wait` reports it as a dead pod, the same outcome a
crashed container already produces), just sooner and more legibly than
exhausting the whole node would. This is deliberately different from the
single-leg shape's own `work` volume below, which carries no `sizeLimit`
at all: `work` there co-hosts the outbox, an operator-raised,
legitimately large artifact (`FS_OUTBOX_MAX_BYTES`), and an emptyDir
`sizeLimit` breach evicts the whole pod rather than merely refusing the
oversized thing -- losing the branch along with the outbox would be the
wrong trade for a run that did nothing wrong. **The composed shape's
`outbox` volume is the same case and is equally uncapped, deliberately: a
leg can still fill the node's disk through it before the client's own
`FS_OUTBOX_MAX_BYTES` check ever runs (that check is a client-side
refusal at fetch time, never a pod-side guard) -- an accepted risk, not
an oversight.** `clone`, `leg-handoff`, `home` and `tmp` hold nothing a
legitimate run grows without bound, so there is no such
legitimate-oversized case to protect for them.

**`--context-secret`'s mount follows the task, not the container named
"agent."** See "Getting a Secret in: `--context-secret`" below for the
flag itself. On this shape the `agent` container is the walker: it never
executes a leg's own harness invocation (see "A leg cannot write the
runner's own state" above), so a credential meant for the run's own task
has no reader there. The Secret is mounted in the `leg` container
instead, the one that actually runs the task.

**A leg's `$HOME` and `/tmp` are rebuilt from nothing before every leg,
never only once at container start.** Locally, `claude-sandboxed` gives
every leg a fresh, ephemeral `$HOME`; this is this shape's equivalent.
Both are this container's own emptyDirs, shared by every leg in the pod:
left leg-writable across legs, leg 1 could plant `~/.gitconfig`
(`core.fsmonitor`, `core.hooksPath`), a claude `~/.claude/settings.json`
hook, or a `~/.pi/agent` extension, and have it fire inside a LATER leg's
own lifetime, before that leg's own sweep -- including overwriting a
reviewer's own verdict after the reviewer wrote it.
`fork-sandbox-k8s-leg-loop.sh` wipes and rebuilds both from
`$RUN_DIR/.leg-setup` (read-only here, owned by the agent container)
before every leg, closing that gap for `$HOME`/`/tmp` specifically. If
the reset cannot empty either one, the loop exits rather than run another
leg on the leftovers, and the walker fails the run on the stale heartbeat.

**`/dev/shm` and System V IPC are not reset.** The pod's containers share
one IPC namespace, so a file in `/dev/shm` or a shared-memory segment one
leg leaves behind is still there for the next. Nothing reads config or
code from either place, so this is a channel between legs, not a way to
make a later leg run something; a local run's legs do not share them.

**What a leg plants INSIDE the clone is a shared limit with local runs,
not something this shape closes.** `.git/config`, `.git/hooks`,
`.claude/settings*.json`, `.pi/` and test scripts a leg commits all
persist in the clone across every later leg, in a pod exactly as they do
in a local composed run's own single, shared clone -- a reviewer that
runs the code under review can be subverted by that code, either way.
Nothing here defends against it: a reviewer/maintainer leg is expected
to exercise judgment about code it is about to trust, the same posture a
human reviewer takes. If a local run ever grows a defense against a
specific clone-side vector, the pod must grow the matching one, but none
exists today.

**A leg runs as this loop's own uid, in its own pid namespace, as its
descendant -- never trust that relationship alone to protect the loop.**
Same-uid `ptrace` is unconditional unless Yama restricts it:
`kernel.yama.ptrace_scope >= 1` ("restricted ptrace") denies a process
from attaching to anything but its own descendants, and this loop is the
leg's ancestor, never its descendant, so no leg can ever declare itself
an allowed tracer of it either. With `ptrace_scope` at `0` or with no
Yama LSM compiled in at all, a leg could `PTRACE_ATTACH` to this loop (or
write `/proc/1/mem`) and release the completion lock early, skip the
sweep, or forge `done` while the real leg is still alive -- reopening
every hole the lock and the sweep exist to close. **`fork-sandbox-k8s-
leg-loop.sh` therefore refuses to start unless `kernel.yama.ptrace_scope`
reads `1`, `2` or `3`: every node that runs a composed pipeline needs
this set, a real node requirement this shape imposes and the operator
must satisfy, not something the pod spec alone can guarantee.**

**The loop survives anything a leg can do to it short of `SIGKILL` from
outside its own pid namespace.** A non-interactive bash running as PID 1
and blocked in `wait` takes `SIGINT`'s default action and exits, even
though a few other signals are already survived with no trap at all by
the kernel's own "a default-disposition signal sent to a pid namespace's
PID 1 is discarded" rule -- a leg is this loop's own descendant, same
uid, same pid namespace, so it can send any signal at will. The loop
traps every externally sendable, default-terminating signal, so none of
them can end it. A leg itself starts with every signal at its default
action, so `timeout` and the harness's own kills still work inside it.
Separately, a leg can damage its own response directory (`chmod` it
unwritable, replace `rc` or `done` with a FIFO or a directory, or swap the
directory itself for a symlink) to make the loop's `rc`/`done` write fail
or land where the walker never looks; the loop recovers -- the leg's captured
stdout/stderr survive whenever a plain `chmod` back is enough, and are
only lost on the rarer replace-the-directory case -- and reports that leg
as failed either way, rather than dying itself. If `done` still is not a
regular file once the lock is free, the walker fails the leg at once. The
loop's own heartbeat files (below) get the same treatment: unlike a
request's own response directory, they are never given a fresh path
between legs, so a leg could otherwise replace one with a FIFO or a
directory and wedge or freeze every later heartbeat.

**A dead or wedged loop (an OOM kill, a node problem -- not a leg's own
doing, which the paragraph above already closes) is noticed in minutes,
not at `FORK_SANDBOX_LEG_TIMEOUT` (6h).** The loop writes a heartbeat, a
fresh timestamp under the hand-off directory, independent of any
in-flight request, on an interval far shorter than the grace/staleness
bounds `fs_run_leg_split` watches it with
(`FORK_SANDBOX_LEG_LOOP_HEARTBEAT_GRACE`/`_TIMEOUT`, default 300s/90s).
As long as it keeps advancing the loop is alive, no matter how long the
CURRENT leg has legitimately been running -- legs may still run for
hours; nothing here caps that.

**A dead leg container shows up as "heartbeat stale"; collect names the
reason.** An OOM kill ends every process in the `leg` container, the
loop included, and with `restartPolicy: Never` nothing restarts it, so the
walker sees only the heartbeat stop (or never start). `collect` reads how
each container in the pod ended from the same pod JSON it lists the
containers from, and for every container whose last end is not
`Completed` with exit 0 it prints a line such as
`container 'leg' of pod <pod> ended OOMKilled (exit 137, memory limit 2Gi)`,
writes the entries to `evidence/container-terminations.json` (`[]` when
nothing ended abnormally; the file is absent only when the pod could not
be read), adds them to `summary.json` as `container_terminations`, and,
on a composed run, adds a `container:` line to `summary.txt`. The leg
container's memory limit comes from `--agent-resources memory=QTY`, else
`K8S_AGENT_LIMITS_MEMORY` in k8s.env (`K8S_AGENT_REQUESTS_MEMORY` sets only
the request, never the cap); with no limit set it falls back to the
namespace `LimitRange`'s default limit, and an `OOMKilled` line comes with
a hint saying so.

**The agent container's own read of a leg's verdict
(`.git/<idx>-verdict.md`) is bounded, the same way a leg's hand-off files
already are.** The clone is leg-writable, so a leg controls this file's
size and type too -- up to the clone volume's own cap, in one line,
which could exhaust the agent container's memory or its run volume. Both
places this is read go through the same bounded, regular-file-only read
(`fs_leg_handoff_read`) a leg's own stdout/stderr already get; a refused
read is treated as no usable verdict, never as an approval the leg never
earned.

**The legacy cluster review loop (`--review-loop` on the fixed-skeleton
shape, below) does not get this split.** `fork-sandbox-k8s-review-loop.sh`
runs every review and fix leg directly inside the same single container
`fork-sandbox-k8s-entrypoint.sh`'s coding leg already ran in -- a
different, much older code path than the composed walker above, built
before this round and not reached by it. Giving it the same isolation
would mean splitting the single-leg pod shape itself, which the vast
majority of real runs still use; that is a larger, separate change this
round does not make. Until it does, treat a `--review-loop` run's review
and fix verdicts as advisory, the same caution the paragraph above used
to state for the composed shape.

**The fixed-skeleton (legacy) shapes above — `--harness`, and
`--review-loop` with a pi reviewer — are untouched.** They dispatch exactly
as they always have, byte-identical argv to `fork-sandbox-k8s.sh`. The
composed path is selected when the preset or pipeline spec is composed, or
when the flags ask for a seat the legacy pod loop cannot run (a non-pi
reviewer, or a maintainer); everything else falls through to the unchanged
legacy exec.

**`FORK_SANDBOX_K8S_WORK_DIR`** overrides the pod work directory the
generated `run.sh` bakes `clone_dir=`/`outbox_dir=` against (default
`/work`, the entrypoint's own hard-coded layout) — a test hook, the same
class as `FORK_SANDBOX_PRESETS_DIR`, never meant for an operator to set on
a real run.

## Egress is sealed, except the proxy

**Stronger than the original design's `pinned` mode, and worth stating
precisely.** By default, the agent pod's egress allowlist is exactly two
entries:

- DNS to `kube-dns` in `kube-system`, on 53/UDP and 53/TCP.
- the model proxy Service, on 8080/TCP.

No port 443. No LAN. No public internet from the agent pod at all. This is the
cluster analogue of a `--network sealed` sandbox, and it is why the
pod can hold no credential of its own: there is nowhere for a leaked one to be
spent from inside the pod.

### `K8S_AGENT_ALLOW_NS`, the one way to widen that

One key opens more: `K8S_AGENT_ALLOW_NS=<namespace>[:<port>][,...]` adds an
egress rule per entry to the agent pod's own policy, letting a run reach a
Service inside the cluster — a shared per-PR preview environment, say — that
the sealed default would deny. Unset (the default, and every install that has
not asked for it) leaves the two entries above exactly as stated.

It is the caller's key on purpose, not something a platform plugin decides.
`fork-sandbox-k8s.sh` reads it, validates it, announces every entry it opens
on stderr, and passes it to the plugin as `--allow-namespace`; `--dry-run`
shows the resulting rules. `docs/k8s-platform.md` has the full reasoning for
that placement — the short version is that nothing the egress gate checks
ever touches a widened namespace, so a widening only a plugin knew about
would pass the gate and quietly falsify this section.

**Setting it makes `K8S_DENIED_PROBE` load-bearing in a new way.** The probe
must name a destination *outside* every namespace listed. Inside one, it is
testing an address the policy now permits: either it answers and the gate
refuses the run outright, or — worse, because it is silent — nothing is
listening, it reads as unreachable for a reason that has nothing to do with
policy, and the gate passes having proved nothing. See "Enforcement varies by
CNI" above for the full shape of that wrong-reason pass. `install` prints the
caveat whenever the key is set.

The rule is a `namespaceSelector` on `kubernetes.io/metadata.name`, never an
`ipBlock` — same DNAT reasoning as `K8S_PROXY_ALLOW_NS` below, applied to a
different pod. Note which is which: `K8S_PROXY_ALLOW_NS` governs what the
*proxy* may dial (model endpoints); this governs what the *agent* may reach.
They compose, they validate identically, and they are not substitutes.

**The cost, stated rather than worked around: a run cannot install anything.**
No `npm install`, no `pip install`, no fetching a package from anywhere.
Whatever a run needs has to already be in the image. See "Limits" below.

`docs/k8s-platform.md` is where the *mechanism* for this lives: a platform
plugin renders the NetworkPolicy-shaped YAML for its cluster's dialect, and
declares what it can and cannot enforce. `fork-sandbox-k8s-platform-generic`
is the one shipped implementation, emitting portable Kubernetes
`NetworkPolicy`.

**Enforcement varies by CNI, so the pod self-tests its own pin before the
agent starts** — the same commitment the original design made for `pinned`
mode, carried through here. `scripts/fork-sandbox-k8s-egress-gate.sh` runs as
an **initContainer**, not inline in the main container, because a policy
engine observed on a real cluster took roughly 15 seconds after pod start to
program the pod's firewall chain: a probe pod reached the entire LAN at t+0
and was blocked only from t+15. An initContainer is the only construct that
guarantees nothing untrusted has run before the gate passes, and the gate
polls rather than checking once, for the same reason.

The gate asserts **both directions, simultaneously**:

- a configured denied address (`K8S_DENIED_PROBE`) must be unreachable, and
- the proxy must be reachable.

The second is not decoration. Without it, a completely broken network — every
route dropped, not just the denied one — passes as a working policy. Fail
closed on either.

**What the denied half actually proves is stronger than "the allowlist is
tight": it proves the allowlist is enforced by anything at all.** The API
server accepts a `NetworkPolicy` object whether or not a single component in
the cluster implements one. A CNI with no policy engine behind it takes every
policy this project applies, reports success, and enforces none of it — the
objects exist, `kubectl get netpol` lists them, and the agent pod has full
egress. Nothing in the apply path can tell that case from a correctly sealed
one, because from the API's side they are identical.

The probe is the only thing that can. That is why `K8S_DENIED_PROBE` is
required for `submit` rather than a nicety, and why it is worth re-checking
after any change to how a cluster does networking: policy enforcement can be
added, removed, or swapped underneath a namespace whose manifests never
changed, and every run in between looks exactly as correct as one on a cluster
that enforces nothing.

`K8S_AGENT_ALLOW_NS` sharpens the same edge, though not in the direction that
first suggests itself. A probe that key has made genuinely reachable fails the
gate loudly (`… is reachable and must not be`) and refuses the run — noisy,
and safe. The silent case is the one to guard: the gate requires the probe to
be *unreachable*, and cannot tell "unreachable because policy denied it" from
"unreachable because nothing was listening there anyway". So a probe must be
both outside every opened namespace **and** an address that would actually
answer if the policy let it through. Pointing it at a dead address inside an
opened namespace satisfies the gate while testing nothing at all — the same
wrong-reason pass the gate's own header warns about for a totally broken
network, reached from the other side.

### Per-run namespace grants: `--allow-namespace` and `--reach-probe`

`K8S_AGENT_ALLOW_NS` is a machine-wide, install-time default: every run on
that install gets the same widening, forever, until an operator edits
`k8s.env` and re-runs `install`. Two runs that need *different* namespaces
cannot both be satisfied by one static key, and a widening set for one task
lingers for every run after it, whether or not that run needs it.

`fork-sandbox-k8s.sh submit` (and `run`, which forwards to it) and
`fork-sandbox.sh --k8s` (which forwards to `submit` in turn) take
`--allow-namespace NS[:PORT]`, repeatable, for exactly this: a widening
scoped to **this run only**, on top of (never instead of) whatever
`K8S_AGENT_ALLOW_NS` already grants machine-wide. Syntax, validation and port
semantics are identical to the static key — a bare `NS` opens every port and
protocol to that namespace, `NS:PORT` opens only that TCP port. Submit
announces each per-run grant on stderr, worded as this run's own, distinct
from the static key's "every run" wording, so an operator reading the log
can tell which is which even when both fired for the same run.

**`--reach-probe HOST:PORT` is required, repeatable, whenever any
`--allow-namespace` is given** — and refused if given without one. HOST must
be `<svc>.<ns>`, `<svc>.<ns>.svc`, or `<svc>.<ns>.svc.$K8S_CLUSTER_DOMAIN`,
and `<ns>` must be one of the namespaces this run just granted; if that
namespace's own grant names a port, the probe's port must match it exactly,
because a probe that can never agree with its own grant would only fail the
gate 60 seconds later for a reason submit could have named at parse time
instead. The requirement itself is the same lesson `K8S_DENIED_PROBE`
already teaches, applied to the opposite direction: a policy the gate never
exercises is not verified, whether that policy is a missing seal or an
unverified widening. Every refusal names the flag and the bad value.

Mechanically, submit renders and applies one additional NetworkPolicy per
run — `fork-sandbox-k8s-platform-*`'s `render-grant` verb, named
`<safe_name>-agent-grant`, selecting only this run's own agent pod by the
Job controller's `job-name` label. It never selects on `fork-sandbox/branch`,
because the per-run claude-proxy pod carries that label too, and it holds
the operator's real access token (see
`docs/k8s-platform.md` for the verb and the `grant=render-grant` capability
key a platform must declare to support it). It is purely additive: it never
touches, and never replaces, the shared `fork-sandbox-agent-egress` seal
`render-policy` renders once at install time. Applied before the Job (and
before the per-run claude proxy, for `--harness claude`), so the egress
gate's `REACH_PROBES` sees it on the pod's very first poll iteration.

**A stale grant left behind by an earlier run on the same branch is refused,
not silently reused.** If a NetworkPolicy named `<safe_name>-agent-grant`
already exists when `submit` runs, it refuses before creating anything, and
names the exact cleanup command
(`fork-sandbox-k8s.sh rm --branch <branch>`) — reusing it would silently
widen the new run to whatever the old one granted, which could be a
different, wider set of namespaces than the new run's own `--allow-namespace`
flags name. `rm` (and `collect`, which routes through it) already deletes a
`NetworkPolicy` by the run's `fork-sandbox/branch` label alongside every
other per-run object, so a normal `rm`/`collect` after a run leaves nothing
stale to trip over on the next submit for that branch. A run whose Job apply
fails, for either harness, is cleaned up the same way, automatically, by
submit's own failure trap.

On the local (non-`--k8s`) path, both flags are refused with a message that
they are `--k8s`-only: a local sandbox has no cluster namespaces to grant.

### Pod host aliases: `--host-alias`

`--host-alias IP=HOST[,HOST...]` (submit, run, and `fork-sandbox.sh --k8s`),
repeatable, adds one entry to the agent pod's `spec.hostAliases`, so inside
the pod each HOST resolves to IP (kubelet writes it into `/etc/hosts`). Use it
when the agent must reach a granted Service under a public name — a TLS
certificate's name, say — that cluster DNS does not serve:

```
--allow-namespace preview-pr-7:443 --reach-probe gateway.preview-pr-7:443 \
--host-alias 192.0.2.20=pr-7.example.com,pr-7-api.example.com
```

IP must be an IPv4 or IPv6 literal (an IPv4 octet with a leading zero is
refused), and each HOST a DNS name: lowercase letters, digits, `-` and `.`,
each label at most 63 characters. Anything else is refused before any cluster
object exists. Nothing checks that IP belongs to a granted namespace: an
alias changes name resolution only, never the pod's egress policy, so it
reaches nothing the pod could not already reach by IP (its `--allow-namespace`
grants, `K8S_AGENT_ALLOW_NS` and the proxies, on a CNI that enforces
NetworkPolicy). Aliasing a name the pod itself relies on, such as its proxy
Service, can only break that run. Refused without `--k8s`.

### One seat's cpu and memory: `--agent-resources` and `--seat-resources`

`--agent-resources cpu=QTY[,memory=QTY]` (submit, run, and
`fork-sandbox.sh --k8s`), at most once per run, sets this run's cpu and/or
memory on the container that runs the legs (see "The agent's container
resources"). Each value given is BOTH the request and the limit, so a heavy
seat — one driving a browser, say — never overcommits its node. It overrides
`K8S_AGENT_{REQUESTS,LIMITS}_{CPU,MEMORY}` for this run only; a key not given
keeps `k8s.env`'s values, and ephemeral storage is untouched. Keys are `cpu`
and `memory`, at least one, each at most once, in either order. Each value
must be a Kubernetes quantity (`2`, `0.5`, `500m`; `4Gi`, `6G`) no larger than
the namespace `LimitRange` max (`K8S_LIMITRANGE_MAX_CPU` /
`K8S_LIMITRANGE_MAX_MEMORY`, default 4 cpu / 8Gi); anything else is refused
before any cluster object exists. Refused without `--k8s`.

A mail thread sets it per seat at grant time instead:
`--seat-resources SEAT=cpu=QTY[,memory=QTY]` on `mail send`, `mail grant` and
`check-grant`, repeatable, one flag per seat (a seat named twice is refused).
The postmaster forwards the part after `SEAT=` as `--agent-resources` to that
seat's k8s wakes only; every other seat on the thread keeps the defaults. The
split exists because nothing below the postmaster knows which seat a run is:
the run-level flag needs no seat, and the grant-level one carries it.
`check-grant` runs the identical quantity and `LimitRange`-max checks, so an
oversized value is refused at kickoff, not when the pod is created:

```
fork-sandbox mail send --from @ci --to @core --subject ... --body - \
    --seat-resources core=cpu=2,memory=4Gi
```

### The agent is told its memory limit

The `handoff.md` prompt `submit` renders, and so the continuation header a
refreshed session is re-sent, carries a `## Memory limit` section after the
context and services sections. It names the memory limit of the container
the agent runs in: `--agent-resources` memory when given (so a `--seat-resources`
grant too), else `K8S_AGENT_LIMITS_MEMORY`, else the namespace `LimitRange`
default. The limit covers the agent's own session as well as everything it
starts, and a container that goes over it is OOM-killed with no report. The
section asks the agent to size anything whose memory grows with its input
on a fraction of that input first, and to report a check that would not fit
rather than run it at full size.

### Checking a grant ahead of time: `check-grant`

`fork-sandbox-k8s.sh check-grant [--allow-namespace NS[:PORT]]...
[--reach-probe HOST:PORT]... [--host-alias IP=HOST[,HOST...]]...
[--seat-resources SEAT=cpu=QTY[,memory=QTY]]...
[--context-ro DIR | --context-secret NAME]` runs
the grant-time half of the checks `submit` runs on these flags — the pairing
rule, the per-probe HOST:PORT/DNS-shape/grant-match checks above,
`--host-alias`'s IP and DNS-name checks, `--seat-resources`' seat-name,
quantity and `LimitRange`-max checks (the ones `submit` runs on
`--agent-resources`),
`--context-ro`'s forks/-only-and-no-links checks, and `--context-secret`'s
name checks (see "Getting a Secret in: --context-secret") — sharing the exact
same functions, so a
grant `check-grant` accepts is one `submit` will also accept later, and a
grant it refuses is refused for the identical reason. It contacts no
cluster: no `kubectl`, and it needs no `k8s.env` at all (every other verb
does). This is what lets kickoff tooling validate a per-thread grant before
a Job is ever submitted for it.

Exit codes: **0** on success, printing to stdout only — nothing else — one
line per flag in the order given: `ALLOW_NAMESPACE=<value>` (one per
`--allow-namespace`, value exactly as given, not normalized), then
`REACH_PROBE=<value>` (same, per `--reach-probe`), then `HOST_ALIAS=<value>`
(same, per `--host-alias`), then `SEAT_RESOURCES=<value>` (same, per
`--seat-resources`), then, only when
`--context-ro` was given, `CONTEXT_RO=<realpath of DIR>`, then, only when
`--context-secret` was given, `CONTEXT_SECRET=<name>` as the last line.
`--context-ro` and `--context-secret` together are refused. **1** for no flags
at all or an unknown option — a usage error. **2** for a refused value,
printing the same message `submit` would print for the same input.

`check-grant` checks the Secret's *name* only. The Secret's labels need the
cluster, so `submit` checks those.

This stdout format IS the grant file format `fork-sandbox mail grant`
writes verbatim — see "Per-thread k8s grants" in `docs/agent-mail.md`.

## Model access: three modes, one built

Model access is **orthogonal to the platform plugin** — every mode below works
the same regardless of which cluster or CNI is underneath. Three modes exist
as an option space; only the first is built.

### 1. proxy — **Status: built.**

The mode described above, and the one `install`/`submit` implement. A
`nginx` `Deployment` this repo ships holds the provider key in a Secret and
injects it into the `Authorization` header of every request it forwards. The
agent pod carries a placeholder string where a key would go and cannot reach
anywhere that would check it.

Concretely, for the OpenRouter upstream v1 ships:

- `K8S_PROXY_UPSTREAM=https://openrouter.ai` — the only upstream host the
  proxy's own `NetworkPolicy` allows on 443.
- Exactly one path is forwarded: `/api/v1/chat/completions`. Everything else
  returns 403 from `nginx`'s own default-deny `location /`.
- The key never appears in the ConfigMap that holds `nginx.conf`. It is
  `include`d from a Secret-mounted file (`upstream-key.conf`, holding
  `set $upstream_key "...";`), so `kubectl get configmap` never shows it, and
  `proxy_set_header Authorization "Bearer $upstream_key"` is the only place
  the value is used.

This is the mode a real provider (OpenRouter, and by extension any API-keyed
service) requires, because the key has to live somewhere.

`install --dry-run` on this legacy `K8S_PROXY_UPSTREAM` path requires a
mode-0600 `pi.env` carrying `OPENROUTER_API_KEY`, the same as a real
install — every `pi.env` credential lookup runs before the `--dry-run`
exit, not after it, so a dry-run cannot certify a config a real install
would then reject.

`K8S_PROXY_ENDPOINTS` is a variant of this same mode for one or more named
upstreams instead of a single one: `K8S_PROXY_ENDPOINTS=<name>=<base-url>[,...]`
registers them instead of `K8S_PROXY_UPSTREAM` (mutually exclusive with
it), each widening the proxy by two exact-match paths,
`/e/<name>/v1/chat/completions` and `/e/<name>/v1/models`. A registered
endpoint is keyless by default (`install` creates no Secret and injects no
`Authorization` header for it) — the common case for a self-hosted
OpenAI-compatible server (vLLM, Ollama, TGI) that needs no credential at
all. An endpoint that does need one — an in-cluster gateway sitting in
front of several models, for instance — can be keyed instead:
`K8S_PROXY_ENDPOINT_KEYS=<name>=<VAR_NAME>[,...]` names a registered
endpoint and the NAME of a variable in `pi.env` holding its credential.
The value itself is never written to `k8s.env` (only the variable's name
is) — `k8s.env` is published for onboarding, so a credential there would
be a credential on a web server. `install` reads `VAR_NAME`'s value from
`pi.env` (permission-checked the same way `OPENROUTER_API_KEY` is),
refusing — naming both the endpoint and the variable — if it is missing or
empty, and renders it into the same `fork-sandbox-upstream-key` Secret as
the legacy path, one `set $upstream_key_<name> "...";` entry per keyed
endpoint (`-` mapped to `_` for the nginx variable name). Both of a keyed
endpoint's locations carry the `Authorization` header — model discovery
would otherwise 401 even though chat completions worked — and every other
registered endpoint (keyless, or keyed under a different name) is
untouched. `install --dry-run` never shows the value: it prints that a
Secret entry *would be created*, naming only the endpoint. One key per
endpoint, shared by every run using it — there is no per-run or
per-operator credential here.

A site that installs from CI, or keeps credentials off laptops, can hold
the proxy's keys in a Secret of its own instead: create it in the
namespace with one data key per variable name (`OPENROUTER_API_KEY` with
`K8S_PROXY_UPSTREAM`, otherwise each `VAR_NAME` from
`K8S_PROXY_ENDPOINT_KEYS`) and set `K8S_PROXY_KEYS_SECRET=<name>`.
`install` then reads nothing from `pi.env` and writes no
`fork-sandbox-upstream-key`. An initContainer in the proxy pod reads the
Secret, refuses an empty value or one holding `"`, `$`, a backslash or a
line break (trailing newlines are dropped), and writes the same
`set $... "...";` lines into an in-memory volume nginx includes. The value
is never printed. Because `install` no longer sees the values, a bad or
missing key shows up as a proxy pod stuck in `Init`, not as an install
error, and changing the Secret does not roll the proxy: run
`kubectl rollout restart deployment/fork-sandbox-proxy`. The name follows
the rules in "Secrets by reference" in
[cluster-postmaster.md](cluster-postmaster.md).

Embeddings are off by default. `K8S_PROXY_ENDPOINT_EMBEDDINGS=<name>[,...]`
opts registered endpoints in to two more exact-match locations each,
`/e/<name>/v1/embeddings` (forwarded to the registered base URL's
`/embeddings`) and the TEI-native `/e/<name>/embed`. The gateway serves
`/embed` at its root, not under `/v1`, so its upstream is the registered
base URL with one trailing `/v1` removed; an opted-in endpoint whose base
URL does not end in `/v1` is a parse-time error, since there is no separate
root URL key. Both locations behave like the endpoint's existing two —
same TLS and `Host` handling, and the same `Authorization` injection when
the endpoint is keyed — but are rate-limited in their own zone
(`fork_sandbox_embed`, 50 r/s per pod, burst 100) so batched embeds from
app code and the agent's own chat traffic (5 r/s, burst 10) cannot throttle
each other. An unknown name, a duplicate, an empty element or trailing
comma, and use on a legacy `K8S_PROXY_UPSTREAM` install are all parse-time
errors. With the key unset the rendered proxy config is byte-identical to
before, so existing installs do not roll the proxy; the agent egress
policy, the proxy's `NetworkPolicy`, and the per-run claude proxy are
unchanged either way.

nginx gives up on an upstream after 60 seconds without a byte from it and
answers 504. That is too short for an endpoint that queues requests (a
gateway in front of a GPU that serves one or two streams at a time, say)
or for a long prompt whose prefill takes minutes before the first token.
`K8S_PROXY_READ_TIMEOUT=<n><unit>` (unit one of `ms s m h d`, e.g. `60m`)
sets `proxy_read_timeout` and `proxy_send_timeout` to that value on every
chat-completions location: each registered endpoint's
`/e/<name>/v1/chat/completions`, or the legacy `/api/v1/chat/completions`.
It is one value for all of them, not a per-endpoint one: the timeout bounds
only the silence between two reads, so a long one costs a fast endpoint
nothing but a slower failure when it hangs. The models and embeddings
locations keep nginx's default. Anything that is not a positive whole
number with one of those units is a parse-time error. With the key unset
the rendered proxy config is byte-identical to before. The proxy still
buffers responses; an upstream that streams should send
`X-Accel-Buffering: no`, which nginx honours.

pi's own OpenAI request timeout (`httpIdleTimeoutMs` in
`~/.pi/agent/settings.json`, default 300000ms/300s) has no environment
override, so a cluster pi seat gives up on a slow upstream at 300s
regardless of `K8S_PROXY_READ_TIMEOUT` above. `K8S_PI_IDLE_TIMEOUT=<n><unit>`
(same shape as `K8S_PROXY_READ_TIMEOUT`: unit one of `ms s m h d`, e.g.
`20m`) sets it instead: fork-sandbox-k8s-entrypoint.sh's
`synthesize_pi_config`/`synthesize_pi_config_list` convert it to
milliseconds and merge it into the generated settings.json as
`httpIdleTimeoutMs`, the same way `defaultProvider`/`defaultModel` are
already generated, without dropping anything else the file holds -- including
this install's own `pi-agent/settings.json`, which `submit` ships as the
`pi-agent-settings.json` ConfigMap key whenever that file exists next to
`fork-sandbox-k8s.sh`. Unset,
it defaults to `K8S_PROXY_READ_TIMEOUT` when THAT key is set: both bound
the same silence on the same request path (seat -> per-run proxy ->
upstream), so an install that raised one wants the other raised too. With
neither key set, pi's settings render exactly as before this key existed.
Anything that is not a positive whole number with one of those units is a
parse-time error naming the key, and so is a value over 2147483647ms
(about 24 days). That is Node's largest timer delay; pi's timers fire at
once past it. A longer `K8S_PROXY_READ_TIMEOUT` fallback is clamped to
that limit instead, since the proxy key itself stays valid.

`http://` is accepted here (and on `K8S_PROXY_UPSTREAM`) when the host is a
literal private IPv4 address (RFC1918, loopback, or link-local), or when it
is a Kubernetes Service DNS name — a host ending in
`.svc.$K8S_CLUSTER_DOMAIN` (`K8S_CLUSTER_DOMAIN` defaults to `cluster.local`,
overridable in `k8s.env` for a cluster with a different domain). A Service
name resolves only inside the cluster's own DNS, so unlike an arbitrary
hostname its privateness needs no DNS lookup to verify — but an
`ExternalName` Service can still CNAME that name to an arbitrary public
host, so the name alone is not a guarantee. What actually holds that gate
up is the proxy's own `NetworkPolicy` egress described below: a `.svc.`
name only stays inside the cluster if the rendered egress policy does not
also carry its port to a public address. The default policy (unset
`K8S_PROXY_ALLOW`) carries any host except
RFC1918/loopback/link-local/CGNAT on port 443, and nothing else, so
`http://` to a `.svc.` name on 443 is refused outright *only while
`K8S_PROXY_ALLOW` is unset* (a CNAME to a public host would otherwise leak
the request's credential in cleartext). Setting `K8S_PROXY_ALLOW` at all —
even an entry that itself opens port 443 publicly — replaces that hard
refusal with `install`'s reachability review, which warns instead of
refusing whenever a matching allow entry actually carries the port to a
public address, naming the endpoint and the matching allow entry, since
opening that port is then a deliberate operator choice rather than a
mistake. The `.svc.` segment is required (not just
any name under the domain), since that is what marks a Service name
specifically. Anything else still requires `https://`. The proxy's own
`NetworkPolicy`
egress otherwise defaults to any host except
RFC1918/loopback/link-local/CGNAT on 443, same as above — a private
endpoint needs `K8S_PROXY_ALLOW=<cidr>:<port>[,...]`
to actually be reachable, since the default policy excepts exactly the
address ranges `http://` is restricted to. A set `K8S_PROXY_ALLOW`
*replaces* that default policy wholesale rather than extending it, so
every endpoint host — not just the one that prompted setting it — needs
its own `<cidr>:<port>` entry, or it becomes unreachable too; `install`
warns when it detects this.

`K8S_PROXY_ALLOW` cannot reliably express "reach a Service inside this
cluster": kube-proxy DNATs a `ClusterIP` to a pod IP *before* egress policy
is evaluated on most CNIs, so an `ipBlock` naming the `ClusterIP` may never
match. `K8S_PROXY_ALLOW_NS=<namespace>[:<port>][,...]` is the DNAT-agnostic
construct for that case: it renders an egress rule selecting the given
namespace by the standard `kubernetes.io/metadata.name` label, on the given
port when one is given, or every port when it is omitted. It *composes
with* `K8S_PROXY_ALLOW` rather than replacing it — a site may need both a
LAN endpoint and an in-cluster one — so both an `ipBlock` rule (from
`K8S_PROXY_ALLOW`, or the default policy when it is unset) and a
`namespaceSelector` rule (from `K8S_PROXY_ALLOW_NS`) can appear in the same
`NetworkPolicy`. Each namespace is validated at parse time against the
`kubernetes.io/metadata.name` label shape, and each port (when given)
against 1-65535; a bad entry is a parse-time error, nothing created.
`submit` (and `run`) against such an install is wired to a named
endpoint with `--endpoint NAME`: the pod's `PROXY_BASE_URL` becomes
the shared proxy's `/e/NAME/v1` location instead of the legacy `/api/v1`
path, which a keyless install never renders. A name that is not
registered is an error listing the registered names. Omitted, `--endpoint`
resolves to `K8S_DEFAULT_ENDPOINT` in `~/.config/fork-sandbox/k8s.env`
when that names a registered entry (announced on stderr), then to the
single registered endpoint when there is exactly one (announced on
stderr), and is an error, listing the names, when there are several —
the same one-candidate rule `agent-sandboxed` applies when resolving a
model, with the site default sitting between the flag and the
one-candidate rule. `K8S_DEFAULT_ENDPOINT` is optional and only
meaningful on an endpoints install: a name it gives must be registered,
or `submit`/`run` is a parse-time error that names `k8s.env` — the
command line never mentions the bad name — and lists the registered
names, never a silent fallthrough to the one-candidate rule. On a
legacy `K8S_PROXY_UPSTREAM` install a set `K8S_DEFAULT_ENDPOINT` is an
error with the same shape as the `--endpoint` refusal there, since that
render has no named endpoints. On a legacy install `PROXY_BASE_URL`
stays the `/api/v1` literal.

App code running inside the pod (as opposed to the agent) reaches an
opted-in endpoint's embeddings routes through that same `PROXY_BASE_URL`,
present in the pod environment under both harnesses: `$PROXY_BASE_URL/embeddings`
for the OpenAI-style route and `${PROXY_BASE_URL%/v1}/embed` for the
TEI-native one.

**`--model` is optional on an endpoints install; the pod discovers the
model facts itself.** `fork-sandbox-k8s-entrypoint.sh` queries
`$PROXY_BASE_URL/models` once, early — after the bare repository is
created but *before* the pod waits for the repository to arrive, so the
probe can never race the host's push landing on a repository that does
not exist yet — the health check the `direct` section below
records as a requirement, now satisfied for the proxy path: a dead
endpoint fails in seconds with a message that treats a connection
refusal from a workstation-class host as the expected, ordinary state
it is, not a bug to chase. Discovery runs only on this path, and only
for a run that will actually use the pi proxy — a pi coding leg or a
`--review-loop` run (the loop always runs pi): the host sets the
`MODEL_DISCOVERY` env var only when the run is wired to a named
endpoint *and* carries one of those, because a legacy
`K8S_PROXY_UPSTREAM` proxy forwards only `/api/v1/chat/completions`,
and a `/models` probe there would 403 and die the pod at startup with
nginx's error page — and a `--harness claude` run without a review
loop talks only to its own per-run proxy, so it must not hard-depend
on the endpoint being up. `K8S_DEFAULT_MODEL` in `k8s.env`, when set,
resolves before this discovery ever runs: `submit`/`run` fill in a
missing `--model` from it (announced on stderr) the same way
`--endpoint` falls back to `K8S_DEFAULT_ENDPOINT` above, so the
site-configured model reaches the pod as if `--model` had been given.
When the pod cannot *read* the context length of the id the run will
use, it **refuses** — at the single point where a guessed value would
be returned, so every path to a guess fails closed. When `--model`
(or `K8S_DEFAULT_MODEL`) was omitted, exactly one model in the listing
is used (and said so); zero or several is an error listing what was
found. The paths that refuse are: the id was given (directly or via
`K8S_DEFAULT_MODEL`) but the listing does not contain it — the error
names the requested id, lists the ids the endpoint does offer, and
points at `K8S_DEFAULT_MODEL` in `k8s.env` as the likely place to fix
it, a renamed or removed catalog entry being the usual cause; the
catalog fetch itself failed or came back unparseable — an
ops-flavoured "the endpoint is not running right now; start it and
resubmit"; and the entry is listed but carries no usable
`max_model_len`. In every case a warning that proceeds is
indistinguishable from success once the pod is reaped — a wrong id
would quietly run a whole round on a guess-low context window — and
failing at pod start costs one launch. Id comparison is
case-insensitive (the gateway's lookup is): a case-variant id that
matches proceeds under the *listing's* canonical spelling, which is
what the run record carries. `--harness claude`
keeps requiring `--model` regardless
of `K8S_DEFAULT_MODEL` — the claude check runs first specifically so a
claude run never silently picks up a pi endpoint's model id, and a
Claude Code model name is never in this listing, so the claude
harness is exempt from the refusal too. The explicit door for all
three paths: `K8S_ALLOW_UNLISTED_MODEL=1` in
`k8s.env` (may only be `1` or unset) permits a launch whose context
had to be guessed, turning the refusal into a warning that names the
guessed value as a guess — for a stale listing, a catalog that
could not be read, or a catalog that reports no window. The same response's `max_model_len` for the chosen
model becomes `models.json`'s `contextWindow` (a missing value
reaches the guess described above, refused by default), and
`maxTokens`
is derived the same way `agent-sandboxed` derives it: a 32768 floor
capped at a quarter of the window. `REVIEW_MODEL`, when set, gets the
window discovered for *its own id* rather than sharing the coding
model's — on a `--harness claude` run `MODEL` is a Claude Code model
name the listing never contains and no pi leg uses (so it is never
checked or looked up against the listing, and the pod's summary names
the review model instead), and the review loop runs pi with
`REVIEW_MODEL`, so the coding model's absent value must not stand in
for the review model's window.

**The context facts travel home with the outbox.** An entrypoint that
ran model discovery writes them to `.fork-sandbox-model` in the outbox
(line 1 stays the bare model id — the pre-existing shape; the facts
append as `context=`, `max_tokens=`,
`context_source=reported|guessed`), and `collect` surfaces them, so a
completed run's record says whether its context was reported by the
endpoint or guessed. That record exists because of the derivation's
own fingerprint: `max_tokens = min(32768, context/4)`, so **32768 is
both the correct reply room on a healthy 131072 window and the broken
fallback context** — a reader grepping for 32768 cannot tell the two
apart. `context=32768` with `max_tokens=8192` is the unambiguous
signature of the fallback; `context=131072` with `max_tokens=32768`
is healthy. On a legacy install `--model` stays
required (the same error text as before), the pod skips discovery
entirely and keeps the 131072/32768 constants the pre-discovery
`models.json` carried, and `--harness claude` keeps the requirement
even on an endpoints install: discovery lists the pi endpoint's model
ids, never a Claude Code model name. A `--harness claude` run without
a `--review-loop` skips discovery entirely too, for the same reason
it must not require the endpoint to be up. Because the agent container has
no readiness probe, a pod that dies in that early discovery can
terminate before submit's repository push lands; when the push fails
for that reason, submit prints the pod's container log — where the
entrypoint's fail-fast message actually is — instead of leaving the
operator with git's bare "connection refused".

**`--pi-args ARGS` appends extra arguments to the pi coding leg's
invocation.** `submit` and `run` accept it and pass it, verbatim, to the
pod's own pi command line — e.g. `--thinking low` for a persona whose
frontmatter carries `thinking:`. That is not cosmetic: a small local
thinking model left at its default can spend its entire reply budget
reasoning and produce no output at all, so such a seat cannot launch on
the cluster without it. It travels exactly the path `--model` takes: the
value lands in the rendered Job's `PI_ARGS` env var, and the entrypoint
splits it on whitespace into an array and expands that array as
arguments — splitting, never eval, never a shell-string interpolation.
Because the value becomes command-line text inside the pod, it is
refused at parse time — a single quote or newline by the same guard the
branch, model and checkout values get, and additionally a double quote
or backslash, because the rendered Job embeds the value as a
double-quoted YAML scalar — with nothing created for a refused value,
and `--harness claude` is refused with it: only the pi harness
starts pi. Unset or empty means the flag was not given — no env var is
rendered and no arguments are added, since an empty string argument
would be a positional pi rejects. `fork-sandbox.sh --k8s` forwards
`--pi-args` unvalidated; the harness cross-check above is what refuses
it, not the dispatcher.

**`--effort LEVEL` sets the claude coding leg's `claude --effort`.**
`submit` and `run` accept it with `--harness claude` only, and only one of
`low`, `medium`, `high`, `xhigh` or `max`. It reaches the pod as the
`CLAUDE_EFFORT` env var. Review legs never get it. `fork-sandbox.sh
--effort` forwards it with `--k8s` and passes it to the local claude CLI
otherwise. The postmaster sets it from a claude seat's `thinking`.

**A claude seat always gets the 1M context window.** Behind the seat proxy
the claude CLI grants a model its 1M window only through its own `[1m]`
alias, so the pod runs `opus`, `sonnet` and `fable` as `opus[1m]` and so on,
and its log says which model it ran (`claude model: opus[1m]`). A full
Anthropic id there (`claude-opus-5-5`, say) would silently run at 200k, so
`submit` refuses one for any claude seat, before anything is created, and
names the alias to use instead. That covers `--model` with `--harness claude`
and every claude seat of a composed (`--run-dir`) run: each step's and each
fix seat's. An id that already ends in `[1m]` is accepted, and so are
`haiku`, non-Anthropic ids served through a claude seat, and every other
harness. A local run is unaffected.

For the same reason a claude seat's `claude-args` must not set the model.
They reach the pod after the seat's own `--model`, so a `--model VALUE` or
`--model=VALUE` there would win and skip both the refusal and the `[1m]`
alias. `submit` refuses any claude seat of a composed run whose claude-args
carry either spelling, naming the seat; put the model in the agent's
`model:` field instead. Other claude-args (`--effort high`, say) are
unaffected.

### 1b. proxy, per-run, for claude — **Status: built.**

`--harness claude` does not fit mode 1 above: OpenRouter's key is a
long-lived provider secret, one shared proxy can hold it for every run, and
reload cost is a non-issue. Claude Code authenticates with the *operator's
own* OAuth access token, which lives hours and belongs to exactly one run —
baking it into the shared proxy's Secret would mean every concurrent run,
whatever its own harness, shares one operator's token and its expiry.
So a claude run gets its own proxy instead: `manifests/k8s/31-claude-proxy.yaml`,
rendered by `cmd_submit` (never `install` — this is per-run, not
cluster-shared) into a Pod, a Secret, and a Service, all named
`$safe_name-claude-proxy`/`$safe_name-claude-token` and labeled
`fork-sandbox/branch: $safe_name`.

**A Pod, not a sidecar.** A sidecar shares the agent container's network
namespace, so the `0.0.0.0/0:443` egress a proxy needs would be the agent's
own route too — that inverts the headline property this whole design
protects (the pod reaches no real internet host). A separate Pod carries
its own network namespace and its own policy. It carries the label
`app: fork-sandbox-proxy`, which is what admits it into the
platform-rendered agent policy's egress, via `--proxy-label
app=fork-sandbox-proxy`, and it also carries `fork-sandbox/role:
claude-proxy` and `fork-sandbox/branch: $safe_name`. It needs, and gets, its
OWN `NetworkPolicy`, rendered alongside it in `31-claude-proxy.yaml`: the
shared `NetworkPolicy` in `30-proxy.yaml` selects `app: fork-sandbox-proxy`
too, and NetworkPolicies union rather than intersect, so leaving the shared
one selecting on `app` alone would ALSO admit ingress into this Pod from
every agent pod in the namespace, not just this run's own — the shared
policy's `podSelector` was tightened to require `fork-sandbox/role:
model-proxy` (which only the shared proxy's own Pod carries) specifically
so it stops doing that, and the per-run policy here — ingress from this
run's own agent Pod alone, on 8080; egress DNS and `443` to the real
Anthropic API, same as the shared policy's egress rule — is what actually
scopes this Pod now. The same role key kept this Pod out of the shared
proxy's own `Service` endpoints, since a `Service` selector has no
ReplicaSet-hash-style extra key the way a `Deployment`'s does — see
`30-proxy.yaml`. **A cluster already running `install` from before this
change needs `install` run again after upgrading**: the shared `Service`
and `NetworkPolicy` selectors changed, and `install` is the only thing that
applies `30-proxy.yaml`. `cmd_submit` waits for this pod to report Ready
before submitting the Job — the egress-gate initContainer probes it, so it
has to be up first.

**The token never appears in rendered YAML.** `cmd_submit` reads the
operator's local OAuth access token (the same `fs_read_claude_credential`
reader `claude-sandboxed` uses locally). Before it reads that token,
`cmd_submit` refreshes the HOST's credential first when less than
`FS_CLAUDE_REFRESH_BEFORE_MIN` (2h) remain on it — `fs_claude_refresh_if_needed`
in `fork-sandbox-lib.sh`, the exact function `claude-sandboxed`'s own
pre-step calls, preceded by the same `fs_claude_token_contract_check` probe.
Both are silent no-ops for a Keychain-backed credential, or when no host
`claude` binary can be found (resolved the same way `claude-sandboxed`
resolves `HOST_CLAUDE_BIN`: PATH, then `~/.local/bin/claude`).

`cmd_submit` then creates the per-run Secret via
`k8s_render_claude_token_secret_manifest` — one jq call that reads the real
token on STDIN ONLY (never argv) and prints a Secret manifest with it
base64-encoded, piped straight to `kubectl apply --server-side -f -`
(client-side apply would copy the whole Secret, token included, into the
`kubectl.kubernetes.io/last-applied-configuration` annotation). This is the
ONE place that ever turns the real token into this Secret's content; the
same function builds it again every time the keeper (below) pushes a
replacement, applied --server-side under the same field manager so the two
applies cooperate rather than fight over ownership. Under
`--dry-run` nothing is created; one comment line says the Secret would be,
with no value. `cmd_submit` still refuses an already-expired token outright
and warns on stderr when it has under an hour left — the same two hard
checks `claude-sandboxed` runs before a local sealed run — but the under-an-
hour warning is now conditional: with a file-backed credential and a host
`claude` binary, it says the keeper will refresh it, because one now will.

**The keeper: what actually keeps a cluster run's token alive.** The pod
itself still cannot refresh anything — but a run no longer dies partway
through just because the operator's token expired mid-run, as long as
`wait`, `run` or `resume` stays running against it. `cmd_submit` records the
resolved credential's file path (never its content) as
`CLAUDE_CREDENTIAL_PATH` in the run directory's `run.env`. `cmd_wait`, given
`--run-dir` (which `k8s_run_tail` always supplies, so both `run` and
`resume` get this automatically), reads that path back and starts
`k8s_claude_keeper_start` in the background for as long as it blocks:

- **Every 2s** it reads the host credential file's access token (a cheap
  local read) and, when it differs from the last token THIS keeper pushed
  — held only as a hash, in a shell variable, never written to disk or a
  log — pushes the new one via `k8s_push_claude_key`.
- **About every 60s**, first in the same tick, it calls
  `fs_claude_refresh_if_needed` itself, so an unattended multi-hour run
  never simply runs out the clock waiting for some other process to
  refresh the host credential — and a refresh IT triggers is pushed in the
  very same tick, costing the pod no extra window on the now-revoked old
  token.
- `k8s_push_claude_key` execs into the run's own proxy pod with the new
  token on stdin only, writes it to a temp file in the SAME writable
  emptyDir the live key lives in (see below), `mv`s it over the live key
  only after `nginx -t` accepts it (keeping a backup and restoring it on
  rejection, so a bad push never breaks the proxy), reloads nginx, and then
  re-applies the Secret with the same manifest builder `cmd_submit` used —
  so the Secret and the live key never drift. It prints one line naming no
  token on success, or one warning on any failure, and never aborts the
  wait either way.
- The keeper starts only once `cmd_wait` has resolved a pod to wait on, and
  stops on every exit path of `cmd_wait` — completion, a dead pod, a
  timeout, a signal — via an EXIT trap (`k8s_claude_keeper_stop`), which
  also protects an in-flight refresh with
  `_fs_claude_refresh_emergency_cleanup`, exactly as claude-sandboxed's own
  live-sync loop does. On a non-`--probe` terminal exit (pod `Failed` or
  `Succeeded`, Job `Failed`, a malformed sentinel), the same trap also
  deletes the run's claude proxy objects and its token Secret, since
  nothing is left to refresh that token; a timeout or `--probe` leaves
  them up. With no `--run-dir`, or a run.env with no recorded
  path (a Keychain-backed credential, or a run submitted before this
  existed), `cmd_wait` starts no keeper and says so once. A hand-run
  `wait --branch NAME` needs `--run-dir DIR` to get a keeper at all — `run`
  and `resume` pass it automatically, but a standalone `wait` only has it if
  the operator passes the run directory `submit` printed. The bare `submit`
  verb starts no keeper either — it prints a note naming the run directory
  and saying the token is only kept alive while `run`, `resume`, or
  `wait --run-dir DIR` is running.

**The proxy's key lives in a writable emptyDir, not a Secret mount.**
kubelet never propagates a Secret update into a `subPath` mount, and there
is no mechanism to reload nginx from one anyway — so `31-claude-proxy.yaml`
mounts an emptyDir at `/etc/nginx/key` instead, seeded once from the Secret
by an initContainer (same image, same non-root `securityContext`) before
nginx ever starts, and left writable in the main container so the keeper
can replace it live. The emptyDir survives a container restart
(`restartPolicy: Always`), so a restarted nginx comes back with the
keeper's latest key, not the Secret's original one.

**Which credential file `cmd_submit` reads is overridable.** Precedence:
`--claude-credentials <path>` (on `fork-sandbox-k8s.sh run`/`submit`, or
resolved and forwarded automatically when launched via `fork-sandbox.sh
--k8s`) beats `CLAUDE_CREDENTIALS` in `claude.env` (see docs/configure.md)
beats a launcher-balanced choice from an operator-configured pool (see
docs/credential-balancing.md) beats the default
`$HOME/.claude/.credentials.json`. `fork-sandbox.sh --k8s` resolves this
same chain itself before delegating and always forwards the result as
`--claude-credentials`, so a configured headroom hook is contacted at most
once per run, never twice.

**The pod's own credential is a placeholder.** The operator's real
`.credentials.json` is passed through `fork-sandbox-k8s.sh`'s own copy of
the stripping filter — `del(.mcpOAuth) | del(.claudeAiOauth.refreshToken,
.claudeAiOauth.refreshTokenExpiresAt)` (kept separate from
`fs_claude_sandbox_credential` in `fork-sandbox-lib.sh`, which
`claude-sandboxed` uses locally and which keeps a placeholder refresh token
rather than dropping it — see docs/claude-sandboxed.md's "Credential
refresh"; the two paths share the early refresh
(`fs_claude_refresh_if_needed`) but not a live-sync loop -- the pod's own
credential never changes after launch, only the proxy's key does, and
that's the keeper's job, not this filter's) — and then
`.claudeAiOauth.accessToken` is overwritten with the literal string
`sandbox` and `.claudeAiOauth.expiresAt` with a far-future constant (the
keeper owns the real token's lifetime; a placeholder that kept the host
token's expiry would look expired to the pod's claude, which holds no
refresh token, while the proxy's key is still good). After that
substitution the file holds no secret (scopes and subscription type
survive; the one thing that could ever be spent does not), which is why it
ships as a ConfigMap key
(`claude-credentials.json`) in the per-run ConfigMap alongside
`handoff.md`, rather than a Secret. Claude Code starts fine on this file and
sends `Authorization: Bearer sandbox`; the per-run proxy is what turns that
into the real header on the way past.

**What Claude Code actually calls, measured on the host beforehand:**
pointed at a local logging proxy configured to refuse every `CONNECT`
(simulating the pod's sealed egress) and to swap the placeholder bearer for
a real one, a full session called exactly one path —
`POST /v1/messages?beta=true`, with an `anthropic-beta` header the proxy
must pass through untouched, nothing else under the base URL — and
separately attempted three direct `CONNECT api.anthropic.com:443` (traffic
that ignores `ANTHROPIC_BASE_URL` entirely). All three were refused; the
run completed normally, fast, and exited 0. So the per-run proxy's `nginx`
conf forwards exactly two `location =` blocks, `/v1/messages` and
`/v1/messages/count_tokens`, to the constant upstream
`https://api.anthropic.com`, with `proxy_http_version 1.1; proxy_buffering
off;` for the SSE stream and a long `proxy_read_timeout`; everything else,
including the direct `CONNECT` attempts, is denied by the sealed egress the
agent pod already runs under — nothing new had to be built to make those
three refusals safe. Env used for the measurement:
`CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1`, `DISABLE_AUTOUPDATER=1`,
`TERM=dumb`, a synthetic `HOME` — the same env the entrypoint's claude
branch launches with.

**Claude review legs share this proxy.** `--k8s --harness claude
--review-loop` with a claude reviewer runs as a composed pipeline, so its
review, fix and maintain legs reach Anthropic through this same per-run
proxy and token as the coding leg. Only `--review-harness pi` keeps the
older pod-side pi loop; see "The cluster review loop" below.

### 1c. proxy, per-run, for codex — **Status: built for composed seats.**

A composed `--k8s` pipeline may seat Codex in any step or fix seat. The leg
uses a custom Responses provider with a placeholder bearer and the run's
`CODEX_PROXY_BASE_URL`. The agent Pod receives no real Codex token, account
id, refresh token or `auth.json`. Codex `turn.completed` usage reaches the
run log through the ordinary runner.

The provider is passed as `-c` overrides and is also written into the leg's
`${CODEX_HOME:-$HOME/.codex}/config.toml` (the pod's own fresh home) before
codex starts. A codex process the leg starts itself, such as an agent
running `codex review`, does not get its parent's `-c` flags; it reads the
same provider from that file. If a `config.toml` is already there, the
provider settings are merged in and win, and everything else in the file
is kept. No token is written to the file: the provider names the
placeholder's env var, and every child process inherits it. The write
happens only inside a pod, and never on a codex home that holds an
`auth.json`.

A separate per-run proxy forwards only Responses and compaction requests to
`https://chatgpt.com/backend-api/codex`. It overwrites Authorization and
`ChatGPT-Account-Id` with the host sign-in access token and account id from
its private key volume. The host keeper refreshes auth and pushes both values
together; the per-run Secret seeds the proxy and is never mounted by the agent.
With `FORK_SANDBOX_CODEX_AUTH_FILE` set, auth is read from that file instead
of `${CODEX_HOME:-~/.codex}/auth.json` and never refreshed: launch refuses a
file without an access token and account id, or whose token expires within
15 minutes, and the keeper only re-reads it and pushes a rotated token. See
"Codex seats in a cluster postmaster" in
[cluster-postmaster.md](cluster-postmaster.md).
The proxy and Secret are removed at run teardown. A mixed pipeline has
separate Claude and Codex proxies and network policies.

A live call to `api.openai.com/v1/responses` with a ChatGPT sign-in token
failed with `401` and `Missing scopes: api.responses.write`. A host Codex
0.158.0 custom-provider probe against the ChatGPT backend succeeded with
an isolated home, the bearer and account header, and a normal `turn.completed`.
See [the feasibility note](codex-k8s-feasibility.md).

Legacy-shaped presets containing a Codex seat use the composed runner on
`--k8s`. `--k8s --harness codex [--model M]` works too: it runs as a
one-step composed run, one Codex code step with model `M`, the same run an
inline one-step Codex `--pipeline` builds. `M` is passed verbatim, so a full
model slug works. Flags a composed run has no seat for (`--effort`,
`--claude-args`, `--pi-args`, `--session-state`, the review and maintainer
flags) are refused by name, and `--network sealed` is refused as for every
`--k8s` run. A preset's own `--harness codex` override is refused on
`--k8s`; seat Codex in the preset's agent instead. The top-level
`--codex-args` flag remains refused; a composed agent's `codex-args` key is
passed to its seat.

### 2. direct — **Status: designed, not built.**

A self-hosted OpenAI-compatible endpoint — vLLM, Ollama, and similar all speak
this shape — needs **no key and therefore no proxy at all**. The pod would
talk straight to the endpoint, and there would be no credential anywhere in
the system: not in a Secret, not as a placeholder, nothing to leak. This is
the cluster analogue of `--network sealed`, and because it removes an entire
moving part (the proxy Deployment, its Secret, its `NetworkPolicy`) it is the
**cheapest and strongest** option here, not a footnote to the built mode.

Its sketched config surface:

```
K8S_MODEL_ACCESS=proxy|direct
K8S_MODEL_ENDPOINT=http://host:port/v1
```

`direct` would skip the proxy Deployment entirely, and the agent pod's egress
policy would allow `K8S_MODEL_ENDPOINT` in place of the proxy Service. The
endpoint can take two placements:

- **In-cluster** — a `Deployment` plus `Service`, keeping the agent pod sealed
  to the cluster network exactly as the built mode does.
- **On the LAN** — a workstation running `ollama serve`, which requires a
  deliberate, narrow LAN egress exception in the agent pod's policy, since the
  default posture denies the whole LAN.

Ollama serves an OpenAI-compatible API at `/v1`, so pi needs no new provider
shape to speak to it — the same `api: "openai-completions"` registration
`fork-sandbox-k8s-entrypoint.sh` already writes for the proxy would work
unchanged, pointed at a different `baseUrl`.

**A consequence for the egress gate that direct mode makes sharp:**
`K8S_DENIED_PROBE` must name an address that is **not** in the current
allowlist. Under `proxy` mode that is easy — the allowlist is DNS and the
proxy Service, and everything else on the LAN is denied. Under `direct` mode
with a LAN endpoint, some LAN egress is *deliberately* permitted, so the
probe has to be a **different** LAN host than the model endpoint. A gate whose
denied probe is actually allowed passes every time and proves nothing — the
exact failure class this project keeps paying to avoid (see
`docs/sandbox-backend.md`'s discussion of a pin that is asserted but never
verified).

**A constraint learned since, worth recording before `direct` is ever
built:** an on-LAN endpoint (an `ollama serve` on a workstation, say) may sit
on hardware shared with other work, and can simply not be there when a run
tries to dispatch to it. `direct` therefore has to health-check the endpoint
before dispatch and fail with a clear message rather than hang waiting on a
model call that will never return. A connection refusal from
`K8S_MODEL_ENDPOINT` is an expected, ordinary state to design for, not a bug
to chase down each time it happens. (The built `proxy` mode performs this
same check for `K8S_PROXY_ENDPOINTS` runs: the pod queries the endpoint's
`/models` path through the proxy at startup, before the repository arrives,
and submit surfaces the pod's log if that failure takes the container down
before the repository push lands — see the mode-1 section above.)

### 3. secret — **Status: designed, not built.**

Mount the provider token directly into the agent pod, from a Secret — the
original design doc's plan, before the proxy was built. Weaker than `proxy`,
because the token is now inside the same blast radius as the agent, but
honest and simple: no proxy to run, no extra hop, no new failure mode.
Reasonable for a cluster where the operator accepts that trade for the
simplicity, but v1 does not build it — the proxy exists specifically to avoid
this trade by default.

## Getting files in: --context-ro

`--copy-files`, as a general "hand the pod a host path that is not the
repository" mechanism, is **not built in v1**. The repository itself
travels the gated push channel described above, and the handoff prompt
rides along as a small ConfigMap-mounted file, which covers the common
cases. What v1 does build, narrower than that general mechanism, is
`--context-ro DIR`: a single caller-chosen directory — gathered notes, a
provisioned cache, anything a run needs that is not in the repository —
pushed into the pod, following the same two-phase gate the repository push
already established.

The transport is the same gated channel, not a new one: `submit` tars the
directory (`tar cf - -C DIR .`) and pipes it over `kubectl exec -i` into
`fork-sandbox-k8s-context-extract.sh`, a POSIX sh script shipped in the
per-run scripts ConfigMap alongside the entrypoint and the inbox writer.
This runs after the repository push and before the `.inputs-complete`
sentinel is written, so a failure pushing the context fails the submit
before the sentinel exists — the pod fails closed on its `INPUTS_TIMEOUT`
exactly as it does for a client that died mid-repository-push. The
extractor applies the same guard `fork-sandbox-k8s-outbox-extract.sh` uses
in the other direction: list the archive before extracting anything, and
refuse the whole thing on an absolute path, a `..` component, or any
symlink or hard link — an untrusted tar stream is never extracted naively,
whichever direction it travels. A symlink or hard link anywhere in `DIR`
is also refused on the host, before `submit` tars anything — by the time
the pod-side extractor would catch the same link entry, the Job already
exists, the pod is already Ready and the repository has already been
pushed, so catching it before any of that is cheaper for the caller and
no less safe.

The directory lands at `/work/context`, a **sibling** of `/work/clone`,
never a descendant — the same structural reason `/work/inbox` and
`/work/outbox` are siblings: the entrypoint's `git add -A` is scoped to the
clone and must never sweep gathered context into a commit. It lives in the
`work` emptyDir, so nothing in the pod spec changes for it. Unlike the
local flag's real `--bind-ro`, an emptyDir cannot be bound read-only per
subdirectory — read-only here is by convention, enforced by a `## Gathered
context` section `submit` appends to the rendered `handoff.md`, telling the
agent where the directory is and asking it not to write there, not by the
filesystem. The directory's real path must be under
`/var/tmp/claude-scratch/forks/`, the same rule the local flag applies to
its bind, and it is capped at a fixed 256 MiB — no `--context-max` flag,
since gathered context is notes and small caches, not a size anyone has
needed to raise — checked twice: on the host before anything is created or
pushed,
and again by the pod-side extractor before it extracts anything, against a
256 MiB literal of its own rather than trusting the byte count the host
passes it. The pod-side cap is `min(passed value, its own literal)`, so a
mistaken MAX_BYTES on the host can only lower the effective cap, never
raise it past the pod's own limit. That literal is a guardrail against a
wrong number, not a boundary against a hostile caller — anything able to
choose what reaches the pod's extractor already has the run of the pod
over that same channel and gains nothing by inflating a size argument.

A run that needs something larger or more specific still than one pushed
directory — a general "hand the pod any host path" mechanism, or a
provisioned cache shared across runs — has no broader answer yet; that
remains a later round, once real usage says what shape it should take.

## Getting a Secret in: --context-secret

`--context-secret NAME` (on `submit`, `run` and `fork-sandbox.sh --k8s`)
mounts the Kubernetes Secret `NAME` read-only at `/work/context` in the
agent container, one file per key. Use it when a task depends on a
credential, such as an API key for a preview environment the seat must
exercise. The handoff gets a `## Context secret` section that names the
Secret and tells the agent to read what the task needs and never print,
copy, log or commit its contents. It never includes a value.

Anything that can create a pod can mount any Secret in its namespace,
whatever its own Secret permissions say. A name in a flag would therefore
hand a seat the provider key if nothing stopped it. Two label rules and a
list of reserved names stop it:

- The Secret must carry the label `fork-sandbox/context=true`. This is the
  opt-in: only a Secret someone labeled for this purpose can be mounted.
- The Secret must **not** carry the label `fork-sandbox/branch`. `rm` and
  the submit failure trap delete Secrets by that label, so a context Secret
  carrying it would be deleted by the first run that used it. The per-run
  Claude token Secrets carry it too.
- Names starting `fork-sandbox-` are refused. Every Secret the installer
  creates starts that way (the upstream key, the postmaster's git
  credentials, the mail API tokens). Names ending `-claude-token` are
  refused too: those are the per-run token Secrets.

The name must also be a DNS-1123 subdomain. `check-grant` and `submit`
check the name and the reserved names with no cluster. `submit` checks the
labels with `kubectl get secret NAME -o json`, after `--dry-run` has
exited, and refuses with a one-line reason when the Secret does not exist,
lacks `fork-sandbox/context=true`, or carries `fork-sandbox/branch`. It
reads only the labels, never the data. `--dry-run` renders the volume and
the mount and skips the label check.

The mount is never on an init container. On the single-leg (legacy)
shape it is on the agent container, the only container that runs the
task. On a composed (`--run-dir`) shape's pod it is on the `leg`
container instead, never the `agent` container -- the `agent` container
there is the walker, which never executes a leg's own harness invocation
itself, so it has no use for a credential meant for the run's own task;
see "A leg cannot write the runner's own state" above. The volume uses
`defaultMode: 0440`; the pod runs with `fsGroup: 1000`, so the group
read bit is enough.

The site creates the Secret in the fork-sandbox namespace and labels it. The
installer does not:

```bash
kubectl create secret generic preview-ctx --from-literal=API_KEY=...
kubectl label secret preview-ctx fork-sandbox/context=true
```

`--context-secret` and `--context-ro` cannot be combined, in `check-grant`,
`submit` and `fork-sandbox.sh`. `--context-ro` extracts its tar into
`/work/context`, the same path the Secret mounts at. A local (non-`--k8s`)
run refuses `--context-secret`: a local sandbox has no Secrets, and
`--context-ro` already hands it a directory. A preset cannot set it.

A thread can carry it as a grant: see "Per-thread k8s grants" in
`docs/agent-mail.md`. The postmaster passes it to every k8s seat on that
thread.

## Getting files in: --thread-dir and --attach-dir

A local sandbox run accepts `--thread-dir DIR` (bound read-only at
`/thread`, where the agent reads `thread.txt`) and `--attach-dir DIR`
(bound read-only at `/attachments`) — the two flags a fleet postmaster
passes on every wake. The cluster path accepts the same two flags and
lands their content at the same two in-pod paths, `/thread` and
`/attachments`, for the same reason `--context-ro` and the repository push
already share one transport instead of each backend inventing its own: the
postmaster's generated prompt names those paths once, and a seat must not
need to know whether the wake it is answering landed on a local bwrap
sandbox or a cluster pod.

The transport is `--context-ro`'s, reused rather than duplicated: each
directory is spooled to its own tar and pushed with its own `kubectl exec
-i <pod> -- sh .../context-extract.sh DEST MAX_BYTES CALLER` over the same
gated channel, in the same window — after the repository push, before the
`.inputs-complete` sentinel — so a failed push fails the run closed rather
than leaving a half-received directory for the agent to find. One detail
does NOT carry over from `--context-ro`: its tar is `tar cf - -C DIR .`,
archiving the directory itself as a top-level member, but `--thread-dir`/
`--attach-dir` archive only DIR's own entries, via the `k8s_spool_dir_entries`
helper in `fork-sandbox-k8s.sh`: a bash `dotglob`/`nullglob` glob over DIR's
top level (no `find`, so this also runs on macOS), each entry added to the
tar as a `./<entry>` child member. `/thread` and
`/attachments` are `emptyDir` mounts that already exist by the time the
extractor runs (see below), unlike `--context-ro`'s destination, which the
extractor creates fresh — and GNU tar's restore of a pre-existing
directory's own metadata, on the one archive member that maps onto it,
fails with EPERM for this uid against a root-owned mount no matter what
that metadata restore would set it to. Archiving entries rather than `.`
means no member ever maps onto the mount point, so that restore is never
attempted. Both flags
are capped at the same `CONTEXT_MAX_BYTES` (256 MiB) `--context-ro` uses,
checked twice, independently, exactly as `--context-ro` is: on the host
before anything is created or pushed, and again by the pod-side extractor
before it extracts anything. They also reuse `--context-ro`'s own `context`
CALLER on the extractor rather than adding new arms — the ceiling is
identical either way, so a separate arm would be pure duplication.

Validation differs from `--context-ro` in exactly one way, deliberately:
`--thread-dir`/`--attach-dir` use `fs_validate_scratch_dir`, the same
whole-scratch-root rule the LOCAL `--thread-dir`/`--attach-dir` flags
apply to their own bind, not `--context-ro`'s narrower rule requiring a
path under `/var/tmp/claude-scratch/forks/`. The postmaster stages both
directories under its own mail root, which sits under the scratch root but
not under `forks/`, so holding these two flags to `--context-ro`'s rule
would refuse every real postmaster wake. Everything else `--context-ro`
checks on the host still applies: DIR must be a real, existing directory,
and it must not contain a symlink or a hard-linked file, refused before
anything is created or pushed — a `tar cf` walk turns either into a link
entry, which the pod-side extractor also refuses, but only after the Job
exists, the pod is Ready, and the repository has already been pushed.

The destination in each case is an `emptyDir` volume, mounted on the agent
container at `/thread` or `/attachments`, rendered only when the matching
flag is given. The mount has to exist before the extractor can write into
it: the pod's root filesystem is read-only, so nothing could `mkdir
/thread` or `/attachments` otherwise. That emptyDir is writable, not
read-only — unlike the local flag's real `--bind-ro`, an emptyDir cannot be
bound read-only per subdirectory, so read-only here is a convention the
agent is expected to honor, not a filesystem guarantee, exactly like
`--context-ro`'s own not-really-read-only emptyDir above. This is accepted
rather than treated as a gap to close: the pod's copy is a disposable
per-wake copy, and the host directory named by `--thread-dir`/
`--attach-dir` is never written back, so an agent writing into its own
in-pod `/thread` or `/attachments` only ever harms its own view of it.

## Getting files in: --session-state, --resume-session, --session-id

A k8s seat keeps the same harness conversation across many wakes the same
way a local seat with `--session-state` does. `submit`/`run` accept
`--session-state DIR`, plus `--resume-session ID` (claude, which discovers
its own id) or `--session-id ID` (pi, which is given one up front) — the
same three flags and the same validation
(`fs_validate_session_flags`/`fs_harness_session_caps` in
fork-sandbox-lib.sh) the local path uses, and the same rule that
`--resume-session`/`--session-id` each require `--session-state`.

The transport reuses `--context-ro`'s own push, into a fixed
`/work/session-store` path: `cmd_submit` tars DIR and pushes it before the
`.inputs-complete` sentinel, `fork-sandbox-k8s-entrypoint.sh` copies it into
the harness's own transcript directory (`~/.claude/projects` for claude,
the pi `--session-dir` for pi) before the coding leg and snapshots it back
right after, so a review loop's own transcripts never leak into what gets
pulled back. `cmd_collect` pulls `/work/session-store` back into DIR before
`fetch`, swapping it in only on success, and reports the newest session id
in `summary.json` (`session_id`/`session_state`) the way a local run's own
summary does — a failed pull leaves DIR untouched and reports the previous
id, so the seat keeps its persona and loses only that one wake's turn.

### A composed run: scoped to the first code step's leg alone

A composed (`--run-dir`) pipeline's own "agent" container still owns
`/work/session-store` exactly as above -- `cmd_submit`'s push and
`cmd_collect`'s pull are unchanged, and do not care whether the run is
legacy-shaped or composed. What differs is how that store reaches the
leg that actually runs the harness: a composed leg executes in the
SEPARATE leg container (see "Composed pipelines on `--k8s`" above),
which never mounts `/work` at all, so the agent
container's `fork-sandbox-runner.sh` (specifically `fs_run_leg_split`,
the pod-relay half of every leg dispatch) bridges the two over the same
request/response files a leg's argv and stdin already cross on:

- Before writing a request's `go` file, `fs_run_leg_split` tars
  `/work/session-store` into that request's own `session.tar` -- but
  only for the pipeline's first code step's own leg (its pass 1 and its
  `--refresh-at` continuations), never for a review, maintain, fix, plan
  or tidy leg, and never for a later code step. Every other leg's
  request carries no such file at all, exactly as if `--session-state`
  had never been given.
- `fork-sandbox-k8s-leg-loop.sh`, seeing `session.tar` on a request, seeds
  it into that leg's own fresh `$HOME/.claude/projects` and flattens it
  into the leg's own cwd-derived project slug too -- the identical trick
  the legacy entrypoint's own seeding, just above, already does, for the
  identical reason: claude's `--resume` lookup is scoped to the current
  project's slug, and a transcript may have landed under a different
  one on a prior leg or pod.
- After the leg exits and the sweep (see the same section) has killed
  everything it could have started, the loop tars that leg's own,
  possibly updated `$HOME/.claude/projects` into `session-out.tar` in the
  response directory. `fs_run_leg_split` reads it back with the same
  bounded, symlink-refusing care `rc`/`stdout`/`stderr` already get
  (`FORK_SANDBOX_LEG_OUTPUT_MAX_BYTES` raised to 256 MiB for this one
  read, since a transcript store routinely outgrows the 16 MiB default
  sized for ordinary leg output), then extracts it through the exact
  same path-traversal guard (`fork-sandbox-k8s-context-extract.sh`,
  `caller=context`) `--context-ro`'s own pod-side push already runs,
  staged into a fresh directory and swapped into `/work/session-store`
  only on success -- a rejected or absent snapshot (an ordinary leg that
  was never handed `session.tar` to begin with, or a session leg that
  crashed before writing one) leaves the store exactly as that leg found
  it.

Nothing here reaches `--resume` on its own: the claude argv itself still
only ever gets `--resume <id>` (the one-shot-per-leg equivalent of the
legacy entrypoint's own splice) on the first code step's pass 1, when
`--resume-session` was given, and never on its own continuations --
identical to `impl_sandbox_cmd`/`cont_sandbox_cmd`'s split for a legacy-
shaped run.

### A claude pod refreshes its own context: `--refresh-at`

`--refresh-at`/`--refresh-max` work on `--k8s` with the same defaults as a
local run: claude only, `--refresh-at 0.5` unless told otherwise, `0`
disables it, `--refresh-max 6`, and pi is refused with the local message.
`cmd_submit` resolves the threshold with the same `fs_refresh_resolve`
(fork-sandbox-lib.sh) the local runner uses, which also resolves
`refresh_ceiling_tokens` (floor(0.8 x the model's context window, assumed
1,000,000 tokens for every claude model but haiku's 200,000, or
`FORK_SANDBOX_CONTEXT_WINDOW` when set): each
leg's own nudge point is `max(T, min(B + T, CEILING))`, B being that
leg's own first usage reading, not the flat threshold -- see
fork-sandbox.sh's "A run that refreshes itself" for why. `submit` also
warns once, before the Job is created, when the brief alone is already a
large share of the threshold (`fs_refresh_warn_brief`). When enabled, the
Job gets `REFRESH_THRESHOLD_TOKENS`/`REFRESH_MAX`/`REFRESH_CEILING_TOKENS`
and `REFRESH_CONTEXT_WINDOW` (the assumed window, used only to warn when a
leg reports a different one),
`run.env` records `refresh_at`, `refresh_max` and
`refresh_threshold_tokens`, and the ConfigMap carries three more keys:
`refresh.sh` (the shared logic, `fork-sandbox-refresh.sh`, so the local
and pod loops cannot drift), `continuation-header.md`, and
`handoff-original.md`. When disabled none of these appear.

In the pod, the entrypoint writes the inbox hook's `.refresh-config`, runs
the first leg, and while a leg leaves a hand-off in the outbox runs a FRESH
claude session (never `--resume`) on the same clone with the original brief
plus that hand-off as its prompt, up to `--refresh-max` continuations. Each
leg gets fresh hook state under `/tmp`, because `/tmp` persists across legs
in a pod, unlike a local leg's tmpfs. The hand-off is moved out of the
outbox to `/work/handoff-N.md`, so it is never harvested as mail. A
continuation (other than the first) that hands off without moving the
branch or writing to its outbox ends the chain as `stalled` rather than
forking another leg from it, its hand-off kept at `/work/handoff-stalled-N.md`. The session
snapshot runs after the LAST continuation, so the next wake resumes the
last continuation's transcript.

`collect` pulls `handoff-N.md`, `continuation-prompt-N.md`,
`events-continuation-N.jsonl`, `claude-stderr-continuation-N.log`,
`refresh.json` and `refresh.log` into the evidence directory, and
`summary.json` gains `refresh` (`none`, `empty-outbox`, `cap`,
`no-handoff`, `leg-error` or `stalled` -- a continuation leg, other than
the first, left a hand-off without moving the branch or writing to its
outbox) and `continuations`
(leg, exit, handoff, handoff_stale). A run with refresh disabled reports
`none` and `[]`; an enabled run whose `refresh.json` did not come back
leaves both keys absent and warns. For legacy Claude seats, collect adds
the cost reported by each captured continuation transcript to
`total_cost_usd`.
Continuations lengthen the pod's runtime inside the same Job deadline, and
a deadline kill skips the snapshot, so the host keeps the last pushed store.

DIR is capped at `CONTEXT_MAX_BYTES` (256 MiB), checked on the host before
anything is created — but unlike every other capped flag here, a store over
the cap does not refuse the run: `submit` warns and the run proceeds with
no push and no `session_state` recorded in `run.env`, so `collect` cannot
pull one back either. Since `--session-state` names a directory the
postmaster passes unchanged on every wake, and the store only ever grows,
refusing outright would wedge every later wake of that seat until an
operator trimmed it by hand; warning instead costs that one wake its
continuity and nothing else. There is no `--outbox-max`-shaped flag to
raise this particular ceiling.

## Per-run services

A repo commits `.agents/sandbox-services/services.yaml` to get throwaway
services on `localhost` — postgres, redis, whatever a run needs beyond a
checkout. The schema, its validation, and the two hard constraints (rootless
images, `SIGTERM`) live in [docs/sandbox-services.md](sandbox-services.md)'s
cluster section, since that file already documents the local path's own hook
contract and this is the same idea for a different backend. What follows
here is specific to this backend.

Absent file, nothing changes: that is the state every existing repo is in.

`submit` and `run` gate this exactly as they gate `--checkout`: pass
`--services-trust-ref REF` to enable it under `--checkout`, naming the
trusted base the checked-out ref is diffed against for changes under
`.agents/sandbox-services/`. `--checkout` with no `--services-trust-ref`
disables per-run services for that run, with a warning naming why — the
spec is data an operator's own `kubectl apply` acts on, and an unanchored ref
may be untrusted.

Three `k8s.env` keys cap what a spec can claim, since a repo — the thing
`services.yaml` lives in — is also the thing an agent can edit:

- `K8S_SERVICES_MAX` — the most services one spec may declare. Default `8`.
- `K8S_SERVICE_MAX_CPU` — the per-service CPU cap, a Kubernetes CPU quantity
  (`500m`, `1`). Default `1000m`.
- `K8S_SERVICE_MAX_MEMORY` — the per-service memory cap, a Kubernetes memory
  quantity (`512Mi`, `1Gi`). Default `1Gi`.
- `K8S_SERVICE_MAX_STARTUP_SECONDS` — the per-service cap on
  `readyWhen.startupSeconds` (see
  [docs/sandbox-services.md](sandbox-services.md)). Default `600` (10
  minutes); a spec's own `readyWhen` with no `startupSeconds` defaults to
  180 seconds, clamped down if this cap is tighter.

A spec over any of these is refused before the Job is even assembled, naming
the offending field and which `k8s.env` key raises it. `submit` and
`validate-services` apply the identical cap.

Two more keys resolve a `services[].image` ref — see
[docs/sandbox-services.md](sandbox-services.md)'s own `services[].image`
section for the full syntax and the resolution rule, repeated only in
summary here:

- `K8S_SERVICE_REGISTRY` — a registry prefix (e.g.
  `registry.example/mirror`). Unset: a `./name:tag` relative ref is
  refused; a plain `redis:7` or any fully qualified ref is unchanged.
  With it set, `./name:tag` resolves to `<prefix>/name:tag`, and every
  OTHER ref (short name, fully qualified, digest) is still unchanged --
  setting this key alone never repoints an existing spec.
- `K8S_SERVICE_REGISTRIES` — a comma-separated allowlist of registry
  hosts a fully qualified `services[].image` may name (the
  `K8S_SERVICE_REGISTRY` host, when set, is always implicitly included).
  Unset: no restriction, today's behavior. Set: an unqualified ref
  (`redis:7`) is refused too -- under an allowlist there is no implied
  default registry, so the author must write the qualified spelling
  (`docker.io/library/redis:7`) and the operator must list its host.

`fork-sandbox validate-services <file>` applies the same two keys the
same way, and prints which rule it applied (unset, or the resolved
prefix/allowlist) alongside the limits line.

### A slow service gets time, not a restart

Kubernetes' own `startupProbe` default (10s period, 3 failures — about 30s)
is nowhere near enough for a service that legitimately takes longer to come
up, such as a database restoring a seed on a shared CPU — and restarting a
sidecar that is still starting only resets its progress, so it can end up
never becoming ready at all. `readyWhen` here never renders that probe on
the service container; see
[docs/sandbox-services.md](sandbox-services.md)'s "What the harness
guarantees on every sidecar" for the dedicated `service-ready` initContainer
that replaces it (and why that container, not the service's own, is where
the check runs — load-bearing for a service bound to `127.0.0.1` only).

`submit`'s own pod-ready wait accounts for this: its budget is **180
seconds (the same base this path always used, covering scheduling and a
cold image pull) plus the longest `readyWhen.startupSeconds` among this
run's services** — so it never gives up before Kubernetes itself would. A
spec with no `readyWhen` changes nothing: the budget stays 180s, exactly as
before this existed.

When the budget still runs out — a service that is actually broken, not
merely slow — `submit`'s error names the unready container(s) by name, with
their restart count, last termination reason and exit code, and a tail of
their log, instead of `kubectl wait`'s own bare "timed out waiting for the
condition". Pod events are not retained on every cluster, so this container
status and log (still readable on the live, not-yet-reaped pod) are the
evidence. Nothing here ever reads or prints the `claude-token` Secret or any
other credential.

## Attribution: fork-sandbox/owner and free-form labels

`kubectl get pods -n fork-sandbox` otherwise shows a pile of
`fork-sandbox-agent-<branch>` objects and nothing says whose run is whose —
fine with one operator, a real problem once teammates share a namespace.
Every object a run creates carries a `fork-sandbox/owner` label, plus
whatever free-form labels the operator opts into, so the namespace reads as
attributed rather than anonymous.

**`fork-sandbox/owner`** is resolved once per `submit`, in order:

1. `K8S_RUN_OWNER` in `~/.config/fork-sandbox/k8s.env`, if set.
2. Otherwise `$USER`, sanitized: lowercased and disallowed characters mapped
   to `-` (the transform object names already apply to a branch), then
   tightened for a standalone label value — every leading and trailing `-`
   removed, capped at 63, and trimmed again after the cap in case it landed
   on a `-`. A branch's sanitized form only ever appears as
   `prefix-component`, so a leftover edge hyphen is harmless there and is not
   here; the extra step is what makes an odd login name such as `..bob`
   render as `bob` rather than as an invalid `-bob`.
3. If neither yields a value — or a sanitized `$USER` still would not be a
   valid label value — the label is simply omitted, never invented and never
   rendered invalid.

A site sets `K8S_RUN_OWNER=ci-blast-radius` so a CI runner's submissions read
as themselves rather than as `runner` or `ubuntu`; a devbox usually needs no
setting at all, since a sanitized `$USER` is already informative. An
explicit `K8S_RUN_OWNER` that is not a valid label value (at most 63
characters, matching `[a-zA-Z0-9]([-_.a-zA-Z0-9]*[a-zA-Z0-9])?`) is refused
before anything is created — an operator-typed value that fails this is a
mistake worth reporting, unlike a generic-but-valid `$USER`, which this
script sanitizes rather than refuses.

**`--label key=value`** (`submit`, `run`; repeatable) and **`K8S_RUN_LABELS`**
(`k8s.env`, `key=value,key=value` — a machine-wide default) add free-form
labels for slicing by purpose, app, or device. Every one of these labels
renders under the fixed prefix `fork-sandbox.io/<key>`, never as a bare key.
A `--label` overrides a `K8S_RUN_LABELS` entry for the same key (announced
on stderr); a key only in the file is left alone. For example,
`K8S_RUN_LABELS=team=example-team` plus `--label app-purpose=demo` on a run
renders both `fork-sandbox.io/team: example-team` and
`fork-sandbox.io/app-purpose: demo`.

The fixed prefix is load-bearing, not decoration: `app` and
`fork-sandbox/branch` are the exact labels this run's per-run claude-proxy
NetworkPolicy selects on to admit ingress to the pod holding the operator's
real Anthropic access token (see "1b. proxy, per-run, for claude" below). A
`--label`/`K8S_RUN_LABELS` entry may never set `app`, `fork-sandbox/branch`,
`fork-sandbox/role`, or `fork-sandbox/owner` — each is refused by name, even
though the prefix already makes a real collision impossible. Every other
validation failure (a key or value that is not a legal Kubernetes label
shape, a missing `=`, a key repeated on the command line or within
`K8S_RUN_LABELS`) is refused the same way, before any object is created.

What these labels are **not**: they are invisible to the model proxy and to
anything upstream of it, so they never attribute model usage or cost — only
who, inside the cluster, a run belongs to.

## The agent pod

The image is the one the container backend already uses,
[images/sandbox/Dockerfile](../images/sandbox/Dockerfile). That work transfers
directly: a container backend and a Job have the same requirement, that the
sandbox's userland comes from the image rather than from a host. Building and
publishing that image for a cluster to pull is the operator's job, not this
repo's — see "Bringing your own image" in the client script's own header
(`scripts/fork-sandbox-k8s.sh`) and in `K8S_IMAGE` below.

The pod spec is the isolation, so it carries the guarantees the backend contract
lists: `runAsNonRoot`, `readOnlyRootFilesystem` with explicit writable volumes,
all capabilities dropped, `allowPrivilegeEscalation: false`, a `seccompProfile`,
and **`automountServiceAccountToken: false`** — which does as much work for
containment here as any egress rule. A `RuntimeClass` of gVisor or Kata raises
isolation strength past anything available locally, and is the one place this
path can be *stronger* than a workstation rather than merely equal — a
platform plugin declares one via the `runtimeclass` capability key in
`docs/k8s-platform.md`; `generic` declares `none`.

**A composed (`--run-dir`) run's pod carries two containers, `agent` and
`leg`, under this exact same posture — see "A leg cannot write the
runner's own state" under "Composed pipelines on `--k8s`" above for what
isolates them from each other and why.** Neither container gains a
capability, root, privilege escalation or a service-account token the
single-container shape above does not already lack; the isolation
between them comes entirely from which volumes each one mounts and
whether that mount is read-only, a property the pod spec states and the
kubelet enforces before either container's own code runs. This is a
deliberate consequence of the posture above: inside one container, a
process cannot become a different uid without a privilege this pod
grants to nobody, so uid separation was never an option here — two
containers, not two users in one, is what "not a dropped capability
answer" looks like.

**The prompt's carrier**, in v1, is a ConfigMap key (`handoff.md`), mounted
read-only alongside the entrypoint and egress-gate scripts and read on pi's
stdin. This is the "small data needed at start" case the original design
flagged as the natural first use of a gated-input mechanism, applied directly
rather than waiting for a general `--copy-files`.

Every key that carries handoff text (`handoff.md`, `review-prompt.md`,
`fix-prompt-header.md`, `continuation-header.md` and
`handoff-original.md`) sits under the ConfigMap's `binaryData`, base64
encoded, not under `data` as a YAML block scalar. A handoff can quote
mail, and mail can hold characters YAML rejects (U+FFFF, most C0/C1
controls) or that kubectl's YAML 1.1 parser treats as line breaks (U+0085,
U+2028, U+2029). In a block scalar those fail the submit or quietly cut the
key short. A `binaryData` key mounts as a file holding the decoded bytes,
just as a `data` key does, so the pod reads exactly what was rendered. The
one normalization is deliberate: trailing newlines become exactly one,
which is what the old block scalar's clip chomping gave the pod, so a plain
handoff's mounted file is unchanged. Scripts the repo ships stay in `data`.
Base64 is about a third larger than the text it encodes, and the whole
ConfigMap must stay under Kubernetes' 1 MiB object limit.

**The pod does not provision itself the way the original design assumed.**
There is no install step, because there is no egress to install anything
with — see "Limits" below. Whatever a run needs is already in the image.

**Scripts ship as a ConfigMap, not baked into the image.** Among them:
`scripts/fork-sandbox-k8s-entrypoint.sh` (the main container),
`scripts/fork-sandbox-k8s-egress-gate.sh` (the initContainer),
`scripts/fork-sandbox-k8s-service-ready.sh` (an initContainer, rendered only
when a per-run service declares a `readyWhen` — see "Per-run services"
above), `scripts/fork-sandbox-k8s-inbox-write.sh` (run on demand, over
`kubectl exec -i`, by the `say` verb — see "The operator inbox" above), and
`scripts/fork-sandbox-k8s-review-loop.sh` (run by the entrypoint after the
coding leg, only when `--review-loop` was given — see "The cluster review
loop" above), and `scripts/fork-sandbox-k8s-leg-loop.sh` (the `leg`
container's own command, for a composed `--run-dir` run only — see
"Composed pipelines on `--k8s`" above; shipped in every pod's ConfigMap
regardless of run kind, the same as the others here, but only a composed
run's pod spec ever names it as a container's `command`). Every one of
them is mounted in from a per-run ConfigMap `submit` renders, rather than
compiled into `K8S_IMAGE`. Iterating on any of them needs no image
rebuild and no registry push — only a re-`submit`.

## Several clusters

`k8s.env` describes one cluster. To run on a second one as well, give it a
name and its own file beside `k8s.env`, `k8s-<name>.env`, holding the same
keys. Every other file in `~/.config/fork-sandbox` (claude.env, pi.env,
profiles, presets) stays shared. A name is a DNS label: lowercase letters,
digits and `-`, at most 63 characters.

```
cp ~/.config/fork-sandbox/k8s.env ~/.config/fork-sandbox/k8s-home.env
$EDITOR ~/.config/fork-sandbox/k8s-home.env      # K8S_CONTEXT, K8S_IMAGE, ...
fork-sandbox-k8s.sh --cluster home install
fork-sandbox run --k8s --k8s-cluster home ... <project> <handoff>
```

`--cluster <name>` is a global option of `fork-sandbox-k8s.sh` (and so of
`fork-sandbox k8s`), given before the verb; `FORK_SANDBOX_K8S_CLUSTER=<name>`
does the same, and the flag wins over it. `fork-sandbox run --k8s
--k8s-cluster <name>` exports that variable, so every `fork-sandbox-k8s.sh`
the run starts, single-leg or composed, uses the named cluster. With no name
at all, `k8s.env` is read exactly as before.

A run submitted to a named cluster records `K8S_CLUSTER=<name>` in its
`run.env` (a default-cluster run records nothing). `adopt`, `resume`,
`peek`, and `wait`/`collect` given `--run-dir` compare that with the
cluster selected now and refuse a mismatch, naming what to pass:
`--cluster <name>`, or no `--cluster` for a default-cluster run. They never
switch clusters on their own, so a run on one cluster cannot be adopted or
reaped through another by accident. To adopt a named-cluster run, use
`fork-sandbox k8s --cluster <name> adopt --run-dir <run-dir>`.
`fork-sandbox-status.sh` probes the run's own cluster and prints that form,
and `--cluster <name>` in its `collect` and `rm` hints.

## Bringing your own image and registry

**A named principle, stated explicitly because it shapes `K8S_IMAGE`:**
fork-sandbox ships a Dockerfile
([images/sandbox/Dockerfile](../images/sandbox/Dockerfile)) and a build script
(`scripts/build-sandbox-image.sh`), and it **never** ships an image, a
registry, or a default image reference. `K8S_IMAGE` in
`~/.config/fork-sandbox/k8s.env` is a fully qualified image ref the operator
supplies. It has no default, and `fork-sandbox-k8s.sh submit` refuses to run
with a clear error when it is unset — the same way it refuses a missing
`K8S_CONTEXT`. There is deliberately no fallback such as `fork-sandbox:latest`:
a pod cannot use a local docker image, so a silent default would only produce
a confusing `ImagePullBackOff` far from the config mistake that caused it.

This is the same "build the thing you trust" stance
`scripts/build-sandbox-image.sh`'s own header states for the local container
backend, carried one step further: a cluster run additionally needs that image
to *reach a registry*, since a pod cannot pull from a local docker daemon. So
where a local run stops at "build it yourself," a cluster run is "build it
yourself, then push it somewhere your cluster can pull from." That extra step
is not a weaker supply-chain story than the local one — if anything it is
stronger here, because the k8s agent pod holds no credential at all (see
"Model access" above), where a locally-run agent may hold a model token. What
the image carries either way is the same: the agent CLIs, and this project's
stance is unchanged that you should build that from source rather than trust
a copy someone else pushed.

"Bring your own" should not mean "figure it out yourself." Concrete options,
roughly in order of least new infrastructure:

1. **A git forge you may already self-host.** Forgejo and Gitea both ship a
   built-in OCI registry — usually a setting to enable, not a new service.
2. **The upstream distribution registry**, `registry:2` — the smallest
   standalone option when nothing else is running yet.
3. **A hosted registry** — GHCR, ECR, Artifact Registry — when the cluster
   already lives in that provider's cloud.
4. **A distro or k3s built-in registry**, where the cluster ships one.

**The gotcha that costs the most time:** a plain-HTTP or self-signed registry
needs the **nodes** to trust it, configured in the container runtime
(containerd's registry config), not just the machine that pushes. A push can
succeed while every pull on every node fails, and the failure shows up as a
pod stuck in `ImagePullBackOff` on the cluster side, nowhere near the
push that "worked." Set this up before the first `submit`, not after
debugging a stuck pod.

`K8S_IMAGE` itself takes whatever ref your registry gives back —
`registry.example:5000/you/fork-sandbox:latest`, `ghcr.io/you/fork-sandbox`,
whatever your setup names it. This document names no real registry, on
purpose: which one to use is a decision for the operator's own cluster, not
this project's to make for them.

### Per-project and per-run images

`K8S_IMAGE` is one value for every run. A project that wants its own image —
built `FROM` the base one, with its own toolchain, browser, prebuilt
virtualenv or seed data baked in (see "Provisioning the clone from the
image" below) — needs its runs on that image while other projects keep the
default. Two more ways to choose the pod image, both operator-controlled,
never read from the repo being run:

- **`--image REF`**, on `submit` and `run` (and forwarded through
  `fork-sandbox.sh --k8s --image REF`): the image for THIS run only.
- **`K8S_PROJECT_IMAGES=<project>=<ref>[,<project>=<ref>...]`** in
  `k8s.env`: a default image for a project, keyed by the basename of that
  project's repo top level (the same identity `fork-sandbox.sh` already
  uses for a local clone). Two repos that happen to share a basename share
  the default; use `--image` for the exception. The top level is resolved
  by git, so a linked worktree or a symlinked checkout is keyed by its
  own directory name, not the main checkout's: list that name too, or
  pass `--image`. When the key is set and no entry matches, the run says so
  on stderr and uses `K8S_IMAGE`.

Precedence: `--image` wins over a matching `K8S_PROJECT_IMAGES` entry, which
wins over `K8S_IMAGE`. With neither set, every run behaves exactly as
before this existed — same image, same pod, same validation. A project
covered by `K8S_PROJECT_IMAGES` needs no `K8S_IMAGE` in `k8s.env` at all; a
plain run still requires it, unchanged.

Both `--image` and a `K8S_PROJECT_IMAGES` ref must be fully qualified —
the same rule `K8S_IMAGE` documents above, but, unlike `K8S_IMAGE`,
actually enforced for these two: they are new inputs with no installed
base to stay compatible with. The resolved image renders on both the
egress-gate and agent containers (the gate needs only bash, `timeout`,
`ping` and `/dev/tcp`, which a derived image keeps since it is `FROM` the
base), is recorded in the run's `run.env` and `summary.json` as `image`/
`image_source` (`flag`, `project` or `k8s-env`), and appears in
`--dry-run` output. A non-default choice is announced on stderr; a run
with neither `--image` nor `K8S_PROJECT_IMAGES` stays silent.

## Provisioning the clone from the image

**The trust anchor is the image, never the repo.** The repo a run clones is
agent-editable; the image is something the operator built and chose. So an
image may carry provisioning logic that runs before the agent starts, while
nothing in the checkout may choose the image or supply code that runs
outside the agent — the same line "Per-run services" draws for
`.agents/sandbox-services/services.yaml` (declarative data from the repo,
never an executable hook).

Locally, a project gets host directories bound read-only into its clone (see
`sandbox-quickstart.md`'s `provision-ro`). A pod has no host: the project's
own image already holds files like a prebuilt virtualenv or seed media at
absolute paths (`/opt/venv`, say), but nothing links them into the clone,
and the project's own instructions expect them at clone-relative paths such
as `.venv/bin/python`. An image may carry an executable at the fixed,
documented path:

    /opt/fork-sandbox/provision

When present and executable, the pod entrypoint runs it once, after the
clone is checked out (including any `--extra-ref` branches) and before the
agent's first leg, as the agent's own user (every container in the pod runs
as uid 1000). Its working directory is the clone; `FORK_SANDBOX_CLONE_DIR`
in its environment holds the clone's absolute path; `HOME` and `PATH` are
the pod's own. It inherits the rest of the entrypoint's environment, but
only those three are a promised contract. Its combined output is captured
to the pod's `/work/provision.log`, bounded by a timeout (300 seconds by
default) that is a hard bound: a provisioner that ignores the TERM sent
at that mark is forcibly killed 10 seconds later.

A non-zero exit or a timeout fails the run before any leg — no
`.run-complete`, no harness call — with the last 40 lines of its output
printed to the pod log first, followed by the verdict line naming the exit
code or the timeout, prefixed `provision:`. Printing the verdict after the
tail, not before, keeps it inside the last-40-lines window that `wait` and
a cluster postmaster's wake record each read back. When no provisioning
executable is present, nothing changes: no log, no exclude-file edit, no
output, the same pod as before this existed. A path that exists but is not
executable, or a dangling symlink, is treated as a build mistake, not as
absent: the run fails before any leg, naming the path.

On success, every path the provisioner CREATED (a symlink, a directory —
whatever `git status --porcelain --untracked-files=normal` reports as `??`
right after it runs) is appended to `.git/info/exclude`, the same exclusion
mechanism `.env.sandbox` already uses: a link or file provisioning puts in
the clone never gets committed and never counts as uncommitted work. If the
provisioner instead modified or deleted a TRACKED file, the run fails
naming the path — exclusion cannot hide that, and silently committing an
image's edits into the agent's own branch, with no author, is the worse
outcome.

A new directory is excluded whole (`/media/`, not each file in it), so
anything the agent later adds under it is never committed either. Link
image-held trees into the clone as symlinks, and create only paths the
agent has no reason to commit into.

The base image (`images/sandbox/Dockerfile`) ships no such executable at
all. A worked example for a derived image:

```dockerfile
FROM registry.example/you/fork-sandbox:latest
COPY --chown=1000:1000 venv /opt/venv
COPY --chown=1000:1000 provision /opt/fork-sandbox/provision
```

```bash
#!/usr/bin/env bash
# /opt/fork-sandbox/provision -- links the image's prebuilt virtualenv into
# the clone at the path this project's own instructions expect.
set -euo pipefail
ln -s /opt/venv "$FORK_SANDBOX_CLONE_DIR/.venv"
```

This project's own scripts never choose which image a run uses, and never
supply or run a provisioning executable of their own — that is for a
project's own derived image to carry, entirely outside this repo. See
"Per-project and per-run images" above for how an operator points a run at
such an image.

## The Kubernetes platform interface

See [docs/k8s-platform.md](k8s-platform.md) for the full contract. The short
version: clusters differ in which policy dialect their CNI enforces, whether
ICMP can be restricted at all, whether a stronger `RuntimeClass` exists, and
where the cloud metadata address lives, and none of that belongs as `if`
statements scattered through the client. `fork-sandbox-k8s-platform-<name>`
is a small plugin — two verbs, `--capabilities` and `render-policy` — that a
cluster-specific implementation provides. `fork-sandbox-k8s.sh` resolves
`fork-sandbox-k8s-platform-$FORK_SANDBOX_K8S_PLATFORM` (default `generic`) on
`PATH` and then beside itself, the identical rule `sandbox-backend.md` uses
for backends.

v1 ships the contract and **one** implementation, `generic`, which emits
portable `NetworkPolicy`. It does not ship a second. Both the egress gate
(whether to add an ICMP probe) and this document's own limits section read
the platform's declared capabilities rather than assuming anything about a
specific cluster.

## The namespace quota

`install` applies a `ResourceQuota` (`fork-sandbox-quota`) that bounds the
whole namespace, so an unbounded run of Jobs cannot starve the rest of the
cluster. Its five limits are optional `k8s.env` keys, read at install time
like every other `K8S_*` key. Unset, each renders the value in the right-hand
column, which is what the manifest has always shipped:

| Key                         | Default | Shape                                   |
| --------------------------- | ------- | --------------------------------------- |
| `K8S_QUOTA_PODS`            | `10`    | positive integer                        |
| `K8S_QUOTA_REQUESTS_CPU`    | `10`    | cpu quantity: `4`, `0.5`, `500m`        |
| `K8S_QUOTA_REQUESTS_MEMORY` | `20Gi`  | number, optional suffix: `512Mi`, `1.5Gi`, `20G` |
| `K8S_QUOTA_LIMITS_CPU`      | `20`    | cpu quantity                            |
| `K8S_QUOTA_LIMITS_MEMORY`   | `40Gi`  | number, optional suffix                |

Raise them when concurrent runs outgrow the defaults. A claude seat is two
pods — the agent and its per-run claude-proxy — so a panel of six claude
seats needs twelve on its own, before a second panel or the shared proxy;
`K8S_QUOTA_PODS` is usually the first limit to hit. Patching the live object
with `kubectl` works only until the next `install`, which renders the quota
again; set the key instead. A malformed value is refused by `install` before
anything is applied, with an error naming the key. Only the shape is checked,
not whether the limit is big enough.

### The namespace LimitRange max

`install` also applies a `LimitRange` (`fork-sandbox-limits`) beside the
quota. Its per-container `max` is two more optional `k8s.env` keys, rendered
the same way:

| Key                         | Default | Shape                                   |
| --------------------------- | ------- | --------------------------------------- |
| `K8S_LIMITRANGE_MAX_CPU`    | `4`     | cpu quantity: `4`, `0.5`, `500m`        |
| `K8S_LIMITRANGE_MAX_MEMORY` | `8Gi`   | number, optional suffix: `512Mi`, `1.5Gi`, `20G` |

Raise them when a container needs more than the default max — a postmaster
given `K8S_POSTMASTER_LIMITS_CPU=12`, say, needs `K8S_LIMITRANGE_MAX_CPU` of
at least `12`, and an `install` to apply it. Every early check against the
`LimitRange` max (the `K8S_AGENT_*` and `K8S_POSTMASTER_*` limit keys,
`--agent-resources`, `--seat-resources`) compares against the configured
value, so a limit above it is still refused before anything is applied. A
malformed value, zero, or a max below the `LimitRange`'s default limit
(1 cpu / 2Gi, which the API server would reject) is refused by every verb
before anything is rendered, with an error naming the key. The `LimitRange`'s
`default` and `defaultRequest` entries are not configurable. A container's
limits still count against the quota above, so a larger limit may also need
more room in `K8S_QUOTA_LIMITS_CPU` / `K8S_QUOTA_LIMITS_MEMORY`.

### The agent's container resources

A pod's work-running container requests `1Gi` ephemeral storage by default.
Under node disk pressure the kubelet evicts first the pods using more
ephemeral storage than they request, so a request of zero would put every
run first in line. CPU and memory use the `LimitRange` defaults: limit
1 cpu / 2Gi, request 250m / 512Mi. A seat running a large test suite can
outgrow 2Gi and be OOMKilled. Six optional `k8s.env` keys set explicit resources on the container that runs the agent's
work, and on it only — the egress-gate init container, the per-run
claude-proxy and codex-proxy pods (sized by `K8S_RUN_PROXY_*`, below) and the
postmaster are untouched, and the `LimitRange` and
quota defaults do not change. Which container that is depends on the pod's
shape:

- **Single-leg (fixed-skeleton) pod:** the one container, named `agent`.
- **Composed (`--run-dir`) pod:** the `leg` container, which runs every leg
  (the claude/pi sessions and the test suites; see "Composed pipelines on
  `--k8s`"). The `agent` container there is the pipeline walker; it gets no
  explicit resources and keeps the `LimitRange` default, as every container
  did before these keys existed.

The keys are named `K8S_AGENT_*` in both shapes. There are no separate
`K8S_LEG_*` keys: one set of keys means "the container that runs the agent's
work", which is why the name reads oddly on a composed pod, where that
container is called `leg`.

| Key                        | Default                 | Shape                                    |
| -------------------------- | ----------------------- | ---------------------------------------- |
| `K8S_AGENT_REQUESTS_CPU`    | unset (see below: the limit, else `LimitRange` `250m`) | cpu quantity: `2`, `0.5`, `500m`    |
| `K8S_AGENT_REQUESTS_MEMORY` | unset (see below: the limit, else `LimitRange` `512Mi`) | number, optional suffix: `512Mi`, `1.5Gi`, `6G` |
| `K8S_AGENT_LIMITS_CPU`      | unset (`LimitRange`: `1`)    | cpu quantity                        |
| `K8S_AGENT_LIMITS_MEMORY`   | unset (`LimitRange`: `2Gi`)  | number, optional suffix            |
| `K8S_AGENT_REQUESTS_EPHEMERAL_STORAGE` | `1Gi` when neither storage key is set; `0` disables | number, optional suffix (or `0`) |
| `K8S_AGENT_LIMITS_EPHEMERAL_STORAGE` | unset (no limit) | number, optional suffix |
| `K8S_AGENT_PRIORITY_CLASS` | unset | existing PriorityClass name (DNS-1123 subdomain) |
| `K8S_AGENT_TOLERATIONS` | unset | comma-separated `key[=value]:effect` |
| `K8S_AGENT_NODE_SELECTOR` | unset | comma-separated `key=value` |

`K8S_AGENT_PRIORITY_CLASS` sets `priorityClassName` on every agent Job pod and on separate per-run Claude or Codex proxy Pods. Unset omits the field. Create the PriorityClass in the cluster first; `install` only checks for it and warns if missing.

`K8S_AGENT_TOLERATIONS` lets agent Job pods schedule onto tainted nodes, for
example a node tainted so only batch work lands there:

```
K8S_AGENT_TOLERATIONS=example.com/batch-only:NoSchedule,example.com/pool=batch:NoExecute
```

Each comma-separated entry is `key:effect`, which renders `operator: Exists`,
or `key=value:effect`, which renders `operator: Equal` with that value.
`effect` is `NoSchedule`, `PreferNoSchedule` or `NoExecute`; `key` is a label
key (an optional DNS-subdomain prefix and `/`, then a name of at most 63
characters) and `value` a label value. A malformed entry, an unknown effect,
or an empty entry (a doubled, leading or trailing comma) is refused at
startup, naming the entry, before any cluster call. Unset or empty renders no
`tolerations:` field at all.

Tolerations go on the agent Job pod only. The per-run Claude and Codex proxy
Pods, the shared `fork-sandbox-proxy` and the postmaster's Deployment never
get them, even though `K8S_AGENT_PRIORITY_CLASS` reaches the per-run proxies:
those are dependencies other pods wait on, and a stall on a flaky node under
one of them stops every agent behind it. `--services` run as sidecar
containers inside the agent Job pod, so they share its node, and its
tolerations, by construction.

`K8S_AGENT_NODE_SELECTOR` pins agent Job pods to labelled nodes. A toleration
only lets a pod onto a tainted node; without a selector it may still land on
any untainted one. To run agents on one tainted node and nowhere else, set
both:

```
K8S_AGENT_TOLERATIONS=example.com/batch-only:NoSchedule
K8S_AGENT_NODE_SELECTOR=kubernetes.io/hostname=node-big
```

Each comma-separated entry is `key=value`, rendered as one `nodeSelector:`
entry; `key` is a label key and `value` a label value, as for tolerations,
and a key may appear once. A malformed entry, a duplicate key or an empty
entry is refused at startup, naming the entry, before any cluster call. Unset
or empty renders no `nodeSelector:` field. Its scope is the tolerations'
scope, for the same reason: the agent Job pod only, never a proxy or the
postmaster.

CPU and memory keys are independent: an unset key renders no field. Kubernetes
defaults an unset request to its limit when a limit is set, before consulting
the `LimitRange`. Thus `K8S_AGENT_LIMITS_MEMORY=6Gi` alone reserves `6Gi`,
not `512Mi`; the same holds for CPU. The `LimitRange` request applies when
both keys for that resource are unset. Set an explicit request with a limit
unless reserving the whole limit is intended.

Ephemeral storage differs. When both storage keys are unset, the work
container renders a `1Gi` request and no limit. There is no default limit
because breaching one evicts the pod, and a clone plus its build output can
legitimately be large. Set `K8S_AGENT_REQUESTS_EPHEMERAL_STORAGE=0` to
render no request. A storage limit set alone also omits the default `1Gi`
request, and Kubernetes then makes the admitted request equal to that
limit, so the default can never exceed an explicit limit. An explicit
positive request can be paired with a limit but cannot exceed it. The
namespace quota and LimitRange have no ephemeral-storage constraints.

To size one run or one mail seat instead, see "One seat's cpu and memory:
`--agent-resources` and `--seat-resources`".

Because the keys live in `k8s.env`, they apply to every pod `submit`
creates — including the seats the in-cluster postmaster launches, whose pod carries the same `k8s.env` (re-run
`install --postmaster` after changing it; see
[cluster-postmaster.md](cluster-postmaster.md)).

A worked example for a memory-hungry seat:

```
K8S_AGENT_LIMITS_MEMORY=6Gi
K8S_AGENT_REQUESTS_MEMORY=1Gi
```

Every value is checked before anything is applied, and a failure names the
key: a malformed or zero quantity (except the storage request `0` disable
value); a request above its limit; a limit above
the `LimitRange` max (`K8S_LIMITRANGE_MAX_*`, default 4 cpu / 8Gi), which would otherwise surface as a pod
admission rejection at submit time; and a request above the `LimitRange`
default limit while its own limit is unset (the pod would get a limit below
its request). A fractional memory or storage value needs a suffix (`1.5Gi`, not `1.5`).

The namespace quota has to leave room for seats at this size.
`K8S_QUOTA_LIMITS_MEMORY` (default `40Gi`) counts the limits of every pod in
the namespace: at `6Gi` per single-leg seat that fits six concurrent seats
(a composed seat also holds the walker's `2Gi` default, so `8Gi` and five
seats), less whatever the proxy and postmaster pods hold (each seat's per-run
proxy: `128Mi` by default, see below), and `K8S_QUOTA_REQUESTS_MEMORY`
(default `20Gi`) bounds the requests the same way, and the request is what
a seat reserves: with only a `6Gi` limit set the request is `6Gi` too, so
three seats fit, not six, and the scheduler needs `6Gi` free on a node for
each. Setting `K8S_AGENT_REQUESTS_MEMORY=1Gi` beside it keeps the request
small. A seat that does not fit
waits for room (below); raise the quota keys with `install` when panels
outgrow it.

### The per-run proxy's resources

A claude or codex seat's per-run proxy Pod (nginx, plus its `seed-key` init
container) is created before the agent and holds its share of the quota while
the agent waits for room. At the `LimitRange` default every waiting proxy held
`2Gi` of `K8S_QUOTA_LIMITS_MEMORY`, so a queue of seats could fill the quota
with proxies until no agent fit. Both containers therefore carry explicit
resources from four optional `k8s.env` keys:

| Key                             | Default | Shape                   |
| ------------------------------- | ------- | ----------------------- |
| `K8S_RUN_PROXY_REQUESTS_CPU`    | `25m`   | cpu quantity            |
| `K8S_RUN_PROXY_REQUESTS_MEMORY` | `32Mi`  | number, optional suffix |
| `K8S_RUN_PROXY_LIMITS_CPU`      | `500m`  | cpu quantity            |
| `K8S_RUN_PROXY_LIMITS_MEMORY`   | `128Mi` | number, optional suffix |

Unlike the `K8S_AGENT_*` keys, an unset key takes the default above, never the
`LimitRange` default. The cpu limit is generous on purpose: the proxy streams
model responses, and throttling it slows the seat. The keys are checked like
the `K8S_AGENT_*` keys, before anything is applied and naming the key: a
malformed or zero quantity, a request above its limit (an unset limit counts
as its default), or a limit above the `LimitRange` max. They reach
postmaster-launched seats through the same `k8s.env`. The shared
`fork-sandbox-proxy` Deployment is not affected.

### A full quota is waited on

When the quota has no room, `submit` waits instead of failing. Two refusals
count, and only these: the per-run claude-proxy Pod's create being refused
(`forbidden: exceeded quota`), and the Job controller being refused the Job's
agent pod (`FailedCreate` events carrying the same message while no pod for
the Job exists). Every other create error stays fatal, exactly as before.
Before creating the proxy Pod, `submit` also checks that the quota has room for
both of the run's pods (proxy and agent) and waits if it does not. Quota is not
transactional, so that check narrows the case where the proxy holds a slot
while its agent pod is blocked; it cannot close it, which is why the two
refusals above are waited on as well.

While it waits, `submit` prints `waiting for namespace quota: pods 10/10` to
stderr at most once a minute, so a log reader can tell a quota wait from a hang.

The wait has a budget of its own, the optional `k8s.env` key
`K8S_QUOTA_WAIT_SECONDS` (a positive integer; default `900`, 15 minutes; a
malformed value is refused naming the key). It is cumulative over the whole
`submit`, and it is separate from the pod-ready budget (180 seconds plus any
sidecar startup window): time spent quota-blocked never counts against that
one, which starts counting once the agent pod can be created. When it runs
out, `submit` fails saying the namespace quota (`fork-sandbox-quota`) was full
for that many seconds, not with a pod-ready timeout, and the usual failure
cleanup runs. The Job-side check reads the Job's events, so it does not wait on
a pod that is merely slow to schedule; a stale quota event with no pod yet is
still read as blocked, within the same budget.

The Job-side check and the pre-check need two read-only grants beyond what
earlier installs carry: `events` (`list`) and `resourcequotas` (`get`). Both
the client Role (`10-rbac.yaml`) and the postmaster Role (`40-postmaster.yaml`)
now grant them. Both reads swallow errors, so a Role without them does not fail
loudly: the Job-side wait just never sees the refusal and the run falls back to
the pod-ready timeout. Re-run `install` (and `install --postmaster`) to pick the
grants up on an existing namespace.

## Concurrent repository pushes

Every `submit` pushes the project's full history into its pod's
`/work/repo.git`, and the `git pack-objects` that push runs on the submitting
host can peak at hundreds of MiB on a large repository. A burst of submits
from one host (a postmaster pod starting several wakes at once is the usual
case) would add those up, so at most `K8S_PUSH_CONCURRENCY` repository pushes
run at once per host (a positive integer; default `2`; anything else is
refused naming the key). Only that push is gated: Job creation, the pod-ready
wait and the small context, thread and attachment pushes are not, and the slot
is released the moment the push returns. The push also runs with
`-c pack.threads=1`, which peaks lower.

Each slot is a lock file, `slot-0` up to `slot-N-1`, under
`/var/tmp/claude-scratch/forks/.k8s-push-slots/` (in a postmaster pod, that is
its data volume), held with `flock` on a file descriptor the submit keeps
open and its push inherits. A submit that is killed mid-push keeps its slot
until the push it started has really ended (the push's git, pack-objects and
kubectl hold the same descriptor), so the cap still bounds the pushes in
flight; such an orphaned push ends at the latest when its pod gives up on
inputs after `INPUTS_TIMEOUT`. The slot frees when the kernel closes the last
copy of that descriptor, so there is nothing stale to clean up. Where `flock` is missing or
the filesystem cannot take the lock, `submit` warns and pushes without the cap
rather than failing.

A submit that finds every slot busy prints one line saying so (the number of
slots, the cap) and one more with the seconds it waited once it gets a slot.
It waits at most `K8S_PUSH_SLOT_WAIT` seconds (default `240`; a positive
integer under `K8S_POD_INPUTS_TIMEOUT`, because the pod's own `INPUTS_TIMEOUT`
is already running while submit waits). When that runs out, `submit` fails
with an error naming both keys and the usual failure cleanup runs.
`K8S_POD_INPUTS_TIMEOUT` (default `300`, a positive integer) is how long each
agent pod waits for its push; set, it reaches the pod as `INPUTS_TIMEOUT`, so a
large burst can queue longer (e.g. `900` with a slot wait of `840`) without
adding slots.

## Limits

Stated rather than solved, in the same spirit `docs/sandbox-backend.md` states
what each backend does not hold:

- **No package installation inside a run — unless `K8S_AGENT_ALLOW_NS` says
  otherwise.** By default egress is sealed to DNS and the proxy, so there is no
  reachable package registry, no `npm install`, no `pip install`, no fetching
  anything not already in `K8S_IMAGE`. Note what that key can therefore buy:
  naming an in-cluster registry mirror restores every one of those, which may
  be exactly the intent, and is a consequence to choose deliberately rather
  than discover.
- **Under `icmp=unfiltered`** — which is what `generic` declares, because
  plain Kubernetes `NetworkPolicy` has no field that denies ICMP — a pod can
  ping-sweep whatever its egress rules leave reachable, and can tunnel data
  out in ICMP echo-request bodies regardless of what the policy's TCP/UDP
  rules say. A platform that declares `icmp=filtered` closes this; `generic`
  does not, and says so rather than implying it does.
- **Under `dns=recursive`** — also `generic`'s declared value — DNS is an
  exfiltration channel: a process that can make DNS queries can encode data
  in the names it asks for, and a recursive resolver forwards them. It is
  also a reconnaissance channel in the other direction: internal cluster
  names still resolve, which leaks the naming scheme of everything else in
  the cluster to a pod that has no other way to see it.
- **The pod's own filesystem, network identity and everything else the pod
  spec controls directly are covered by the guarantees above** — this list is
  specifically the gaps that remain even when every guarantee holds, not a
  restatement of them.

This project states limits rather than implying coverage a given cluster does
not actually have. A future platform that closes one of the ICMP or DNS gaps
should update this section, not just its own `--capabilities` output.

## What transfers from the container backend

Not nothing — this is the second port, and the first one paid for several
lessons:

- The backend contract survived a second implementation without bending, which
  is what made it worth extracting. `docs/k8s-platform.md` follows the same
  discipline for the platform layer: write the contract, implement it once
  against a real constraint, and only then consider a second implementation.
- An image-based sandbox must supply its own toolchain. A Job needs this exactly
  as a container does, and the image already exists.
- passwd and group synthesis, so an unmapped uid resolves. (The container
  backend's synthesis is inside `sandbox-backend-container`; a Job instead
  runs as a fixed, known uid via the pod's `securityContext`, so this
  particular problem does not recur here the same way — there is no unmapped
  uid to synthesize for.)
- **Exit-code discipline.** Take the authoritative status from the runtime's own
  record. The container backend learned this the hard way: an inspect field read
  0 for a container that was still running, so any path where attach returned
  early would have reported success for a run that never finished. The analogue
  here is the pod's terminated container `exitCode`, which is exactly what a Job's
  own status reports — the entrypoint's own `exit "$pi_rc"` is what that
  field ends up holding, and nothing wraps or reinterprets it in between.

## Open questions

Two of the six the design started with are resolved by decisions taken during
implementation. The rest are unchanged.

1. **Credentials for unattended runs.** Resolved differently than the question
   assumed: v1 sidesteps it rather than answering it. The agent pod holds no
   credential of any kind — see "Model access" above — so there is no
   stripped, short-lived token to mint at submit time and nothing for a CI
   trigger's longer-lived key to threaten. This only fully applies to `proxy`
   and `direct` mode; `secret` mode, if it is ever built, reopens this
   question for whoever chooses it.
2. **What runs the agent inside the pod.** Resolved:
   `scripts/fork-sandbox-k8s-entrypoint.sh`, a small dedicated entrypoint
   shipped as a ConfigMap, not `fork-sandbox.sh` in a passthrough-backend
   mode. The passthrough-backend option this question raised was flagged at
   the time as "precisely the shape that becomes a sandbox that lies if it is
   ever reachable outside a pod" — building the small dedicated entrypoint
   instead avoids that risk entirely rather than mitigating it.
3. **Repositories with no reachable remote.** Resolved: no longer a
   limitation at all. See "Getting the repository in: by push, not by clone"
   above — a pushed repository needs no remote, so this capability loss the
   original design accepted does not exist in what got built.
4. **Concurrency and quota.** Still open. `manifests/k8s/00-namespace.yaml`
   sets a namespace `ResourceQuota` (configurable, see "The namespace
   quota" above) and `LimitRange`, which bounds the
   cluster-wide blast radius of a runaway fleet, but nothing yet bounds how
   many runs one person or one pipeline can have in flight at once.
5. **The operator inbox.** Resolved: `fork-sandbox-k8s.sh say` writes an
   addendum into a running pod over the same `kubectl exec` channel `submit`
   and `fetch` already use — see "The operator inbox: reaching a pod after
   it starts" above for the mechanism and "Every run is gated, and the gate
   is an initContainer" above for why this does not weaken the gating
   property. What is still missing is visibility: there is no cluster
   equivalent of `fork-sandbox-status.sh`'s addendum count, so an operator
   has no way to confirm a `say` landed short of the pod's own eventual
   commit or report.
6. **Seeding a large read-only cache.** Still open; a volume shared across
   runs still needs a lifecycle, a writer and a story for staleness, and v1
   has no cache-bearing run to force the question.

## Deliberately not done

Scoped out of v1 on purpose, not overlooked:

- **A second platform implementation.** Contract plus `generic` only — see
  `docs/k8s-platform.md`.
- **`--review-only` on Kubernetes.** It is refused with `--k8s` until the
  cluster path can review an existing checkout.
- **The tidy-history leg in a pod.** A composed `--k8s` run's own fetch
  seam means the pod never reaches it; see "Composed pipelines on
  `--k8s`" above for the recorded skip and why publishing a rewrite from a
  pod is not just unbuilt but structurally out of reach (no fetch-back
  means no host-side ref to verify against).
- **A second model-access upstream.** OpenRouter only; see "Model access"
  above for why the shape is a new proxy config file, not a rewrite, when a
  second one is added.
- **The PVC / results-pod upgrade path.** v1 idles the pod, as originally
  planned.
- **`status` / `logs` subcommands.** `kubectl` already does both, against the
  Job and pod this client creates with ordinary, discoverable names and
  labels.
- **Any change to `sandbox-backend-*`.** Kubernetes is explicitly not a
  backend — see "This is a run mode, not a backend" above, and
  `sandbox-backend.md`'s own "Kubernetes — deliberately not a backend"
  section.
- **No double isolation.** The pod could run the container backend inside
  itself, and it should not: once the pod spec is right, isolating twice buys
  little and costs the host-path assumptions this design exists to shed.
- **No push credential**, for the reasons in "Credentials" above.
- **No dedicated orchestrator pod.** The client is whatever submits.
