# `fork-sandbox.sh configure`

`fork-sandbox.sh` needs a little per-machine config before it can run
anything:

| file in `~/.config/fork-sandbox/` | holds |
|---|---|
| `pi.env` | `OPENROUTER_API_KEY` — a real secret, mode 0600 |
| `agy.env` | `GEMINI_API_KEY` — a real secret, mode 0600, for `--harness agy` (a Gemini API key only; see [docs/agy.md](agy.md)); optionally `GOOGLE_GEMINI_BASE_URL`, the https upstream of the per-run key proxy. No other key may be set there. Under account profiles each profile's `PROFILE_<name>_AGY_ENV` replaces it ([account-profiles.md](account-profiles.md#agy-follows-the-profile)) |
| `model.env` | `MODEL_ENDPOINT`, `MODEL_ID`, `MODEL_CTX` — a local model endpoint |
| `k8s.env` | `K8S_CONTEXT`, `K8S_NAMESPACE`, `K8S_IMAGE`, `K8S_PROJECT_IMAGES` (a default image per project, overridden by `--image`; see "Per-project and per-run images" in [docs/kubernetes-runs.md](kubernetes-runs.md)), `K8S_PROXY_UPSTREAM`, `K8S_DENIED_PROBE` |
| `claude.env` | `CLAUDE_CREDENTIALS` — a path to read instead of `$HOME/.claude/.credentials.json` for every `--harness claude` leg on this machine, e.g. to point sandbox agents at a separate team-plan account. Missing file or key means today's default (that file, falling back to the login Keychain on macOS). Beaten by `fork-sandbox.sh`'s own `--claude-credentials <path>` for one launch (which also works, and is forwarded, on the `--k8s` path); `fork-sandbox-k8s.sh`'s own direct entry point reads this same key the same way. `CLAUDE_CREDENTIAL_POOL` + `CLAUDE_HEADROOM_HOOK` are an alternative to a single `CLAUDE_CREDENTIALS` pin — an operator-configured pool balanced by a headroom hook plugin; see [docs/credential-balancing.md](credential-balancing.md) for the pool/hook contract and precedence. `fork-sandbox-discover-claude` only reports whether a credential is ready (see below) — none of these three keys are on the allowlist a discoverer can target, so `configure` does not write this file |
| `profiles.env` | Account profiles: `PROFILE_<name>_CLAUDE_POOL`, `PROFILE_<name>_CODEX_HOME`, `DEFAULT_PROFILE` and `REPO_RULE` — named bundles of the Claude credentials and codex login a run may use, chosen by who launched the run (an explicit `--claude-credentials`, the launching Claude Code session's own login, or the default), with optional per-repo rules that refuse a launch under the wrong profile. With this file present, `CLAUDE_CREDENTIALS` and `CLAUDE_CREDENTIAL_POOL` in `claude.env` are refused. See [docs/account-profiles.md](account-profiles.md). `fork-sandbox-discover-claude` reports the profile a launch would resolve; `configure` does not write this file |
| `kit.env` | `AGENT_KIT_SKILLS`: extra skills for the agent kit, names separated by spaces and/or commas, each a directory under `$HOME/.claude/skills`. Every run on this machine binds them read-only into every seat, beside the review kit. `fork-sandbox.sh --kit-skill <name>` adds more for one launch. A missing file or key means an empty kit. `configure` does not write this file |
| `coder-mode.env` | `CODER_MODE_*` — the `sandbox-coder-mode` skill's seats and ceiling: which harness and model each kind of leg uses (`CODER_MODE_HARNESS`, `CODER_MODE_MODEL`, `CODER_MODE_NETWORK`, the `REVIEW` and `MAINTAINER` sets), or `CODER_MODE_PRESET` naming one preset in place of all of them. A file with no composition keys means the skill routes every round adaptively. The skill owns the key list; these are read by the orchestrating session, not by any script, and `configure` does not write the file |
| `limits.env` | `RUN_MEMORY_MAX`: caps the local runner's own process tree memory, a systemd size — digits with an optional `K`/`M`/`G`/`T` suffix, or a percentage from 1 to 100 like `60%` (e.g. `RUN_MEMORY_MAX=8G`). Anything else is refused at launch, naming the file and the key. Covers only the `bwrap` backend's process tree — under `FORK_SANDBOX_BACKEND=container` the agent and its tools run in docker's own cgroups, which this cap never reaches. `RUN_SCOPE=off` disables the per-run systemd scope entirely (see [below](#the-per-run-systemd-scope)) even where one is otherwise available; any other value for the key is refused at launch, the same way. A missing file or key means no cap and the scope left on. `configure` does not write this file |
| `runs.env` | `FORK_SANDBOX_RUN_RETENTION_DAYS`: how many days after a local run ends before `fork-sandbox prune`, which every launch starts in the background, removes its `clone/`. Missing means 14; `0` turns the automatic prune off. See [docs/prune.md](prune.md). `configure` does not write this file |

Assembling that by hand means copying key names out of docs and typing a
`chmod 600`. `configure` does it instead: it discovers what is already on
this machine — an `OPENROUTER_API_KEY` in your environment, a local model
endpoint, a kubectl context — shows you what it found, and writes the
pieces you pick into the files above, **except `coder-mode.env`,
`claude.env`, `profiles.env`, `kit.env`, `limits.env` and `runs.env`** -- none has a target on the
allowlist a discoverer can write to, so `configure` never installs anything
into them; see the rows above.

```
fork-sandbox.sh configure [--remove] [--all] [--dry-run]
```

## The picker

Running `configure` with no flags runs every installed discoverer (see
below), then shows what they found: a label, where it came from, and a
safe rendering of the value — a secret is always shown masked to its last
4 characters, e.g. `…a91f`. Pick with `fzf` when it is on your `PATH`
(`TAB` to select, `ENTER` to confirm); otherwise a numbered plain-text list
takes a line like `1 3 4`, `all`, or nothing to cancel.

A candidate that already has a value in your config is marked
`(replaces existing)`. Picking it merges into the file: the existing
`KEY=value` line is replaced in place, every other line — other keys, your
own comments — is left exactly as it was.

Some candidates are informational only — nothing is written for them, they
just tell you something is already working. `fork-sandbox-discover-claude`
is the one that ships with this repo: it reports whether `claude` has a
credential ready, since `fork-sandbox.sh` finds that credential on its own
at run time and there is nothing to install.

`configure` needs a terminal to run its picker. Without one, and without
`--all`, it refuses outright rather than guess:

```
$ fork-sandbox.sh configure < /dev/null
Error: configure is interactive and needs a terminal to pick candidates.
Pass --all to take every candidate non-interactively -- the mode a script
driving this should use.
```

## `--remove`

```
fork-sandbox.sh configure --remove
```

Same picker, run against what is *currently set* instead of what a
discoverer found: every allowlisted key that has a value in your config
files, shown the same way (a secret masked, a plain value in full). This
never includes `coder-mode.env`'s keys — they are not on the allowlist, so
`--remove` cannot offer them; edit that file by hand to change or clear
them. Pick what to take back out. Since this deletes rather than adds, an
interactive run asks for one more `y/N` confirmation before it writes
anything.
Removing the last key from a file leaves the (possibly empty) file in
place — deleting a file you may have hand-commented would be a surprise,
not a convenience.

## `--all` and `--dry-run`

`--all` skips the picker and takes every candidate (add) or every
currently-set key (remove) — the flag a script uses to drive `configure`
without a terminal.

`--dry-run` stops one step short of writing: it prints what *would* be
written or removed — the target and the same masked rendering the picker
showed — and touches no file. A secret's real value is never printed by
`--dry-run` any more than it is printed anywhere else.

## The per-run systemd scope

Every local run launches inside its own transient `systemd-run --user
--scope` unit, with `OOMPolicy=continue`, whenever that is usable on the
host — so a tool inside the sandbox that gets OOM-killed (a huge
`shellcheck` run, say) takes down only itself, not the runner. This is
always on, with no key to opt in: `limits.env`'s `RUN_MEMORY_MAX` and
`RUN_SCOPE=off` (see the table above) only adjust it.

Where `systemd-run` is missing, there is no reachable `--user` manager
(macOS, most containers, a bare box), or the manager refuses the requested
`RUN_MEMORY_MAX` (no memory controller delegated to it), the run launches
exactly as it did
before this existed — silently, unless `RUN_MEMORY_MAX` was set, in which
case one warning goes to stderr that the cap was not applied.

Each run records what happened to it: `scope=<unit>` (or `scope=none`) and,
when set, `memory_max=<value>` in the run's `run.env`, and a matching line
in its `sandbox.log`.

## Adding a discoverer

A discoverer is any executable named `fork-sandbox-discover-<name>`,
resolved on `PATH` first and then beside `fork-sandbox.sh` — the identical
rule `fork-sandbox-k8s.sh` uses to resolve
`fork-sandbox-k8s-platform-<name>` (see [k8s-platform.md](k8s-platform.md)),
kept identical on purpose: one resolution rule for the whole project, not
one per plugin family. `configure` runs every discoverer it can find; there
is nowhere to register one beyond dropping it on `PATH`.

It implements two verbs:

```
fork-sandbox-discover-<name> discover
fork-sandbox-discover-<name> value <id>
```

**`discover`** prints zero or more candidate lines to stdout,
**TAB-separated, metadata only, never a secret value**:

```
id<TAB>target<TAB>label<TAB>source<TAB>display
```

| Field | Meaning |
|---|---|
| `id` | Stable, matches `^[a-z0-9][a-z0-9_-]*$`, unique within this discoverer. `configure` namespaces it as `<name>/<id>` for display; `value` is always called with the plain id. |
| `target` | `<file>:<KEY>`, from the allowlist below. The literal `-` means informational only: shown in the listing, never selectable, no value ever read for it. |
| `label` | A short human name, e.g. `OpenRouter key`. |
| `source` | Where it was found, e.g. `$OPENROUTER_API_KEY` or `~/.config/openrouter/key`. |
| `display` | The safe rendering `configure` shows. **For a secret this must already be masked** (last 4 characters, e.g. `…a91f`) — for a non-secret it is the value in full. `configure` shows this and never reads the real value unless the candidate is selected. |

**`value <id>`** prints the raw value on stdout and nothing else. `configure`
calls this **only** for an id the user actually selected — never while the
picker is still deciding, and never for an informational candidate.

That split is the whole point: a secret never enters the picker, never
reaches `fzf`'s stdin, and is read only once, for exactly the candidates
that were chosen.

### A complete example

A discoverer that finds a token in an environment variable:

```bash
#!/usr/bin/env bash
set -euo pipefail

mask() { local v="$1"; if (( ${#v} <= 4 )); then printf '…%s' "$v"; else printf '…%s' "${v: -4}"; fi; }

case "${1-}" in
    discover)
        if [[ -n "${MY_THING_TOKEN:-}" ]]; then
            printf 'env\tpi.env:OPENROUTER_API_KEY\tMy thing token\t$MY_THING_TOKEN\t%s\n' \
                "$(mask "$MY_THING_TOKEN")"
        fi
        ;;
    value)
        [[ "$2" == env ]] && printf '%s' "${MY_THING_TOKEN:-}"
        ;;
    *)
        echo "Usage: $(basename "$0") discover|value <id>" >&2
        exit 1
        ;;
esac
```

Name it `fork-sandbox-discover-mything`, put it on `PATH`, and
`fork-sandbox.sh configure` finds it.

### The allowlist, and why a discoverer cannot just name a path

`fork-sandbox.sh` is blanket-approved in most permission setups (see
[permissions.md](permissions.md)), so once launched it runs unsupervised. A
discoverer is an executable found on `PATH` — a plugin supplied by whoever
set up this machine, not code this repo has reviewed. If a discoverer could
name an arbitrary file to write, running `configure` would be equivalent to
running whatever that plugin says, which defeats the entire point of a
narrow blanket approval.

So a discoverer never supplies a path. It supplies a `target` string, which
`configure` looks up in a fixed table compiled into `fork-sandbox.sh`:

| target | secret |
|---|---|
| `pi.env:OPENROUTER_API_KEY` | **yes** |
| `agy.env:GEMINI_API_KEY` | **yes** |
| `agy.env:GOOGLE_GEMINI_BASE_URL` | no |
| `model.env:MODEL_ENDPOINT` | no |
| `model.env:MODEL_ID` | no |
| `model.env:MODEL_CTX` | no |
| `k8s.env:K8S_CONTEXT` | no |
| `k8s.env:K8S_NAMESPACE` | no |
| `k8s.env:K8S_IMAGE` | no |
| `k8s.env:K8S_PROXY_UPSTREAM` | no |
| `k8s.env:K8S_DENIED_PROBE` | no |

A target that is not a key in this table is refused by name — loudly, with
the discoverer and the bad target named in the error — and the candidate
that named it is dropped without being written anywhere. There is no flag
and no code path that writes outside `~/.config/fork-sandbox/`.

Adding a new target means editing this table, which is a reviewed change
to a script the user already trusts. It is not something a discoverer can
do by itself, ever — that asymmetry is the security boundary, not an
oversight to work around.

Before a value is written at all, `configure` also checks it: non-empty
after trimming, no newline or carriage return (one would inject a second
`NAME=VALUE` line — a real escalation when the file is `k8s.env`, since
`K8S_CONTEXT` picks which cluster a run talks to), the same character
check `fork-sandbox-k8s.sh` applies everywhere it builds a command, and a
`http(s)://` shape for the two endpoint targets.
