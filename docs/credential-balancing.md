# Balancing Claude credentials across a pool

A single pinned `CLAUDE_CREDENTIALS` (see [docs/configure.md](configure.md))
works until the account behind it runs low on quota mid-fleet. This document
covers the alternative: an operator-configured pool of credential files, with
an operator-installed hook deciding which one has headroom right now. This
repo ships the mechanism — the pool/hook plumbing and its contract — never
the policy. Which account is healthy is answered entirely by the hook,
installed outside this repo, so no real quota tool or account name is ever
named here (see the repo's own `CLAUDE.md`).

One machine serving more than one billing owner wants **account profiles**
instead — named bundles of a Claude pool and a codex login, chosen by who
launched the run; see [account-profiles.md](account-profiles.md). With a
`profiles.env`, the pool keys below move into it (setting them in
`claude.env` too is refused); `CLAUDE_HEADROOM_HOOK` stays here and
balances any multi-entry profile pool under the same contract.

## Config (`~/.config/fork-sandbox/claude.env`)

| Key | Meaning |
|---|---|
| `CLAUDE_CREDENTIAL_POOL` | Colon-separated list of absolute credential file paths — the candidates. Every entry must be absolute, contain no whitespace, and pass the same unsafe-character check every credential path does; a colon in a path is therefore unsupported, since colon is the list separator. |
| `CLAUDE_HEADROOM_HOOK` | A plugin **name**, not a path — see "Resolving the hook" below. Must match `^[a-z0-9][a-z0-9-]*$`. |

Both keys are set together, or neither: a pool with no hook has no way to
pick a candidate, and a hook with no pool has nothing to judge. Setting
`CLAUDE_CREDENTIALS` (the single pin) alongside `CLAUDE_CREDENTIAL_POOL` is
also refused — two sources for one fact is a setup mistake, not something
this repo resolves silently by picking a winner. Every one of these is a
hard error at launch, before anything is created.

## Cluster postmaster

`k8s.env` uses `K8S_POSTMASTER_CLAUDE_CREDENTIAL_POOL` and
`K8S_POSTMASTER_CLAUDE_HEADROOM_HOOK` together, with
`K8S_POSTMASTER_HEADROOM_DIR` supplying the executable plugin. The pool
contains laptop paths at install; the pod receives the matching Secret mount
paths as `CLAUDE_CREDENTIAL_POOL` and the same hook name as
`CLAUDE_HEADROOM_HOOK`. The single-file alternative is
`K8S_POSTMASTER_CLAUDE_CREDENTIALS_FILE`. These forms are mutually exclusive.
Install validates the pool and all token files before rendering.

| Setting | Local launch | Cluster postmaster |
|---|---|---|
| Pool paths | `claude.env`, local files | `k8s.env`, copied into one Secret as in-pod paths |
| Hook plugin | `PATH` or beside launcher | Executables from `K8S_POSTMASTER_HEADROOM_DIR` on pod `PATH` |
| Single credential | `CLAUDE_CREDENTIALS` | `K8S_POSTMASTER_CLAUDE_CREDENTIALS_FILE` |

On a postmaster spawn, the hook also receives `FS_BALANCE_THREAD` (thread
id), `FS_BALANCE_AGENT` (seat address), and
`FS_BALANCE_ROOT_HEADERS_FILE` (path to a file containing the root message's
headers). A policy may inspect a thread header to choose an account. The
repository passes these values through without interpreting them. They are
unset outside postmaster spawns; the hook argv contract is unchanged.

## Precedence

For any run with at least one `--harness claude` leg:

```
--claude-credentials  >  CLAUDE_CREDENTIALS  >  the pool/hook balancer  >  today's default
```

Today's default is `$HOME/.claude/.credentials.json`, falling back to the
login Keychain on macOS. The balancer never runs for a run with no claude
leg — a pure-`pi` run never touches the hook.

`fork-sandbox.sh configure` is a separate exception to that rule: its
`claude` discoverer (`scripts/fork-sandbox-discover-claude`) runs this same
balancer on every `configure` invocation, for any harness, so its report
matches what a real run would resolve. `configure` runs every discoverer
unconditionally, so a configured pool means the hook is invoked once per
`configure` run too, not just once per claude leg — and, per "No timeout is
imposed" below, a hung hook hangs `configure` the same way it would hang a
launch.

The credential the balancer chooses flows through the exact same resolution
as an explicit `--claude-credentials` or `CLAUDE_CREDENTIALS`: resolved to an
absolute path, checked for unsafe characters, and required to exist. A
balanced choice naming a missing file is a hard error, exactly like a typo in
`--claude-credentials` — the pool is operator-authored, so a bad entry is
this run's problem to raise, not to swallow.

This is one precedence chain, one implementation
(`fs_balance_claude_credential` in `scripts/fork-sandbox-lib.sh`), shared by
both places a Claude credential gets read: `fork-sandbox.sh`'s local path,
and `fork-sandbox-k8s.sh`'s direct entry point. `fork-sandbox.sh --k8s`
resolves the chain itself and forwards the result into
`fork-sandbox-k8s.sh run`'s own `--claude-credentials`, so the hook is asked
at most once per run rather than once per script.

## Resolving the hook

`CLAUDE_HEADROOM_HOOK=<name>` becomes the executable `fork-sandbox-headroom-
<name>`, resolved on `PATH` first (so a checkout works before `install.sh`
has run) and then beside the calling script. This is the identical rule
`fork-sandbox-k8s.sh` uses to resolve a `fork-sandbox-k8s-platform-<name>`
plugin — one resolution rule for the whole project, kept identical on
purpose.

A name is required instead of a path for the same reason a `configure`
discoverer cannot name a path (see [docs/configure.md](configure.md), "The
allowlist"): config a blanket-approved script trusts unconditionally must
not be able to point it at an arbitrary executable outside the plugin
convention.

An unresolvable name — nothing on `PATH`, nothing beside the script — is a
hard error naming the plugin name it looked for and where it looked.

## The hook contract

```
fork-sandbox-headroom-<name> <candidate-path>...
```

- The pool entries are passed as argv, in the order `CLAUDE_CREDENTIAL_POOL`
  lists them — minus any candidate cooling down after a usage-limit
  failure (see "Cooldown after a usage-limit failure" below). The hook may
  therefore receive a subset of the pool, and must not assume it sees every
  entry.
- No stdin, no secrets — argv carries paths only.
- No timeout is imposed. A hook that hangs blocks the launch; that is the
  operator's own hook to fix, not something this repo works around.

Exit behavior, in full:

| Exit | Stdout | Meaning |
|---|---|---|
| `0` | Exactly one line, byte-equal to one of the argv candidates | That candidate is the choice. |
| `0` | Anything else — empty, multiple lines, a path not in the candidate list | A broken contract. **Hard error**, naming the hook and quoting what it printed. Never a silent fallback. |
| `2` | (ignored) | The hook's own considered answer: no candidate is routable right now (e.g. every account looks unhealthy). **Hard error**, telling the operator to pin `--claude-credentials` to override. |
| anything else nonzero | (ignored) | Hook failure. A **warning** names the hook and the exit code, and the launch falls through to today's default credential chain — a crashed plugin must not brick every launch on the machine. |

The health-gate policy — what "routable" or "healthy" means — lives
entirely in the hook. This document defines only the contract above.

## Cooldown after a usage-limit failure

A hook usually judges headroom from a cached quota reading, and that reading
can be minutes old. A burst of launches can then all be balanced onto a
credential whose window has just filled; each run dies seconds after start
with a harness error like

```
You've hit your 5-hour limit · resets 3:30am (America/Los_Angeles)
```

and the hook keeps choosing that credential until its cache refreshes. To
close that gap, the launcher keeps a short per-credential **cooldown**.

**Trigger.** Any claude leg of a run (code, continuation, review,
maintainer, fix) whose harness error is a Claude usage-limit message:
the 5-hour window, the weekly one, or any "hit your … limit" wording,
matched loosely and case-insensitively. The cooldown is recorded for the
credential the run resolved, whichever tier chose it (`flag`, `claude-env`,
`balance`, `default`, `profile`). A pinned run that hits a limit still
tells the balancer about that credential. A usage-limit failure is never
retried on the same credential: the leg-retry machinery
(`FS_LEG_RETRY_DELAYS`) already treats it as not retryable.

**Expiry.** The reset is parsed from the message: a wall-clock time, maybe
a date (`resets Dec 7, 3pm (America/Los_Angeles)`), plus an IANA zone in
parentheses. The cooldown lasts until the next occurrence of that moment
after the failure. A message with no parseable reset gets a fixed
60-minute cooldown. Any expiry is capped at 7 days out. Parsing is done in
Python (`zoneinfo`), so it works the same on Linux and macOS.

**State.** One small JSON file per user, on the machine that balanced the
run:

```
${XDG_STATE_HOME:-$HOME/.local/state}/fork-sandbox/claude-cooldowns.json
```

It maps each canonical credential path to its expiry (`until`, epoch
seconds, and `until_iso`) and the message that triggered it, for humans.
Writes are serialized with an `flock` on `claude-cooldowns.json.lock`
beside it and land by temp file plus rename, so a burst of concurrent
launches cannot tear it; every write also prunes expired entries. A missing
file means no cooldowns. A corrupt one also means no cooldowns, with a
warning, and the next write replaces it. Neither ever blocks a launch.
**Deleting the file clears every cooldown**, and that is the only control
there is: no command lists or clears cooldowns.

**Where it is recorded.** Recording happens where each path first learns a
leg's harness error, in the same process family that balanced:

- A local run (`fork-sandbox.sh`): the runner records it as soon as the leg
  dies, so launches still in flight benefit right away.
- A `--k8s` run, direct or spawned by a cluster postmaster: the pod cannot
  reach the balancing machine's state, so the runner in the pod only reports
  the message and when the leg died in its `summary.json`
  (`claude_usage_limit_error`, `claude_usage_limit_at`).
  `fork-sandbox-k8s.sh collect` records the cooldown from that report, on
  the laptop or postmaster that balanced the run. A legacy single-seat
  claude pod writes no `summary.json`, so collect reads every claude event
  stream it captured instead (the coding leg's and each continuation
  leg's, the last leg first), taking the stream's modification time as the
  moment of failure. Collect can run long after the failure (an adopted
  run, say), so the expiry still counts from the failure, not from the
  collect; a reset that has already passed by then records nothing. A
  postmaster pod's state is ephemeral, so its cooldowns
  are lost when the pod restarts. That is acceptable: the worst case is
  the behaviour without cooldowns.

**Filtering.** Only the balancer tier filters, for the machine-wide pool
and for a multi-credential account profile alike. Before calling the hook,
it drops every candidate whose cooldown has not expired and prints a note
naming each one. **The hook may therefore receive a subset of the pool**,
still in `CLAUDE_CREDENTIAL_POOL` order; argv, stdout and exit semantics
are otherwise unchanged. If every candidate is cooling down, the hook is not
called at all: the launch is refused with the same hard error as a hook's
exit 2, naming each credential's cooldown expiry and saying to pin
`--claude-credentials` to override.

An explicitly chosen credential (`--claude-credentials`,
`CLAUDE_CREDENTIALS`, a profile's single credential, or today's default)
is never refused over a cooldown. If it is cooling down, the launch prints
one warning line with the expiry and goes ahead.

**Recording.** A run that records a cooldown prints one line naming the
credential and the expiry. Its `summary.json` and run log row carry
`claude_credential_cooldown_until`, an ISO UTC timestamp. The key is absent
on every other run.

### Codex

A codex leg gets the same cooldown, for its codex login. Only these
things differ from the Claude cooldown above:

- **Trigger.** Any codex leg (code, review, maintain, fix, any pipeline
  seat, local or `--k8s`) whose harness error is a codex usage-limit,
  rate-limit or credits-exhausted message. The patterns live in one
  function, `fs_codex_usage_limit_error` in `scripts/fork-sandbox-lib.sh`.
  They are matched loosely, so a transient 429 counts too: codex retries
  those itself before it gives up. A codex error is never leg-retried.
- **Key and state.** The canonical codex home the run took its login from:
  the profile's codex home, or `${CODEX_HOME:-~/.codex}`, or the directory
  of `FORK_SANDBOX_CODEX_AUTH_FILE`. The state lives in
  `codex-cooldowns.json`, beside `claude-cooldowns.json`. Deleting it
  clears every codex cooldown.
- **Expiry.** Taken from the first of these that gives a reset after the
  failure:
  1. The reset the message states: codex's `Try again at 3:30 PM`, or
     `Try again at Dec 7th, 2026 3:30 PM`, or `Try again in 2 days 3 hours`.
     codex prints the time in its own local zone and does not name the
     zone.
  2. The reset of the newest rate-limit snapshot whose window is at or
     past 100% (`rate_limits.primary`/`secondary`, with `used_percent`
     plus `resets_at` or `resets_in_seconds`). Snapshots are read from
     the leg's own event stream and from the rollout logs written during
     the leg.
  3. 60 minutes.

  The reset is worked out where codex ran: in the runner, or inside the
  pod, so the zoneless time is read in codex's own zone. A pod reports it
  as `codex_usage_limit_reset`, beside `codex_usage_limit_error` and
  `codex_usage_limit_at`, in its `summary.json`. A pod keeps no rollout
  logs, so in a pod the snapshot comes from the event stream alone.
- **At launch.** Nothing is filtered or refused, because codex has one
  login per profile and no balancer. A run with a codex leg whose codex
  home is cooling down prints one warning line, naming the home and the
  expiry, and then launches.
- **Recording.** The key in `summary.json` and the run log row is
  `codex_cooldown_until`.

## Recording (`run.env`, `summary.json`, and the run log)

A run with a claude leg gets two extra keys, wherever that run's outcome is
recorded — `run.env`, `summary.json`, and the JSONL row
`sandbox-run-log.py` appends:

- `claude_credentials_source` — the chosen path made absolute, or the
  literal `default`. Its directories are resolved, but a symlink in its last
  component is kept: a credential mounted from a Kubernetes Secret
  (`credentials.json -> ..data/credentials.json`) updates by swapping that
  link chain, so a run that watches the file keeps following it. Cooldowns
  and account profiles still key on the fully resolved file.
- `claude_credentials_via` — `flag` | `claude-env` | `balance` | `default`,
  naming which of the four precedence tiers actually decided it. Under
  account profiles it is `flag`, `balance`, or `profile` (the profile's
  single credential, or its first after a crashed hook).

A run whose claude leg died on a usage limit also records
`claude_credential_cooldown_until` (see the cooldown section above); one
whose codex leg died on a codex usage limit records `codex_cooldown_until`
(see "Codex" there).

Every run also records `account_profile` and `account_profile_via`
(`flag` | `session` | `default` | `none`) — see
[account-profiles.md](account-profiles.md#recording).

Token material is never recorded — paths only. See
`scripts/sandbox-run-log.py`'s own header for how to group stats on these
fields (`stats --by claude_credentials_via`, for instance, answers how often
a fleet actually rode the balancer versus a pin versus the default).

## A neutral example hook

Invented paths, an invented headroom source — nothing here names a real
quota tool. This hook favors whichever candidate its own (imaginary) headroom
file lists first as healthy, and answers "no routable candidate" only when
none of them are:

```bash
#!/usr/bin/env bash
# fork-sandbox-headroom-example -- picks the first candidate an operator's
# own (invented) headroom source still lists as healthy.
set -euo pipefail

healthy_accounts="$(cat /etc/example-fleet/healthy-accounts.txt 2>/dev/null || true)"

for candidate in "$@"; do
    account="$(basename "$candidate" .json)"
    if grep -qxF "$account" <<< "$healthy_accounts"; then
        printf '%s\n' "$candidate"
        exit 0
    fi
done

echo "example-headroom: no candidate in $*" \
    "is in healthy-accounts.txt" >&2
exit 2
```

Installed as `fork-sandbox-headroom-example` on `PATH`, with:

```
CLAUDE_CREDENTIAL_POOL=/etc/example-fleet/team-a.json:/etc/example-fleet/team-b.json
CLAUDE_HEADROOM_HOOK=example
```

## Does not cover: postmaster triage

`fork-sandbox-postmaster.sh`'s own triage classifier leg reads
`CLAUDE_CREDENTIALS` directly out of `claude.env` — it does not call
`fs_balance_claude_credential`, so it does not ride a configured pool. An
operator who replaces a `CLAUDE_CREDENTIALS` pin with
`CLAUDE_CREDENTIAL_POOL` + `CLAUDE_HEADROOM_HOOK` gets every launcher leg
balancing onto a pool account while triage keeps reading
`$HOME/.claude/.credentials.json` — the possibly-exhausted account this
mechanism exists to stop defaulting to. This is a known gap, not an
oversight to route around by hand: the `UNRESOLVED_TO`/postmaster area is
out of scope for this mechanism (see below), and whether triage should get
the balancer or an explicit documented exclusion is an open question for
whoever picks that up next.

## Out of scope

- Shipping any real headroom hook in this repo — the operator's own hook
  lives outside it; this repo ships only the contract, the mechanism, and
  test fakes.
- The local (non-`--k8s`) path's `--dry-run` exiting before its credential
  check runs — a known, separately tracked gap, unrelated to the balancer.
- Any change to token stripping, retry logic, or the `pi`/`codex` credential
  paths, none of which this document's mechanism touches.
- Moving a run that hits a usage limit onto another credential mid-run, and
  any command for listing or clearing cooldowns (delete the state file).
- `fork-sandbox-postmaster.sh`'s triage classifier leg — see "Does not
  cover: postmaster triage" above.
