# `--harness agy` — the Antigravity CLI

`agy` is Google's own agent harness for its Gemini models. `--harness agy`
runs it itself in the sandbox, rather than reaching a Gemini model through a
generic agent loop. **Local runs only** for now: `--k8s` (and any preset seat
that would run on a cluster) is refused with a clear error.

## Setup

1. Install the CLI on the host (`curl -fsSL https://antigravity.google/cli |
   bash`), or build the sandbox image, which carries it
   (`scripts/build-sandbox-image.sh`; `--agy none` leaves it out).
2. Put a **Gemini API key** in `~/.config/fork-sandbox/agy.env`, mode 0600:

   ```
   GEMINI_API_KEY=...
   ```

   (`fork-sandbox.sh configure` can write it; see [configure.md](configure.md).)
   `GOOGLE_GEMINI_BASE_URL` may also be set there: it is the **key proxy's
   upstream** (below), and must be `https://`. Nothing else may be: the
   launcher refuses an `agy.env` that sets any other key, a missing file or
   key, an `http://` base URL, and a file not owned by you at mode 0600 or
   stricter, all **before the clone**, naming the file. Under
   [account profiles](account-profiles.md#agy-follows-the-profile) the key
   file is the resolved profile's `PROFILE_<name>_AGY_ENV` instead.
3. The host needs `python3` (the key proxy) and, under bwrap, `socat` (the
   bridge).

**Never the operator's Google login.** Using a consumer Antigravity sign-in
from a third-party harness can get the account suspended, so no OAuth token,
keyring entry or ADC file is ever bound or passed: the sandbox's `$HOME` is a
fresh directory with no `~/.gemini`, and the provider is chosen for the one
session with `--settings '{"modelProvider":"gemini"}'`, which writes nothing.

## The key never enters the sandbox

The Gemini key is long-lived and billable, so an agy sandbox never holds it —
not in its environment, its files, or any process's argv. Instead:

- **One proxy per run, on the host** (`scripts/fork-sandbox-agy-proxy.py`,
  whose header is the full description). The runner starts it before the first
  agy leg and every agy leg of the run shares it — implement, review, fix,
  maintain, any pipeline or preset seat. It reads the key from `agy.env`
  itself (never from a command line), listens on a unix socket in a mode-0700
  directory of its own under the run dir, forwards only the `/v1beta` calls
  agy makes, drops whatever credential the client sent and adds the real key,
  and streams responses back unbuffered. It logs method, path and status per
  request to `agy-proxy.log` in the run dir, never a header value. A run with
  no agy seat starts none.
- **The sandbox half is a bridge**: the backend's `--bridge`
  ([sandbox-backend.md](sandbox-backend.md#bridges-in-pinned-mode)) publishes
  the proxy's socket at `127.0.0.1:48117` (`FS_AGY_BRIDGE_PORT`) inside. The
  sandbox's env file is generated per run, mode 0600, and holds exactly
  `GEMINI_API_KEY=` a fixed, **non-secret placeholder**
  (`FS_AGY_PLACEHOLDER_KEY`, worth nothing if it leaks, like claude's
  placeholder refresh token) and `GOOGLE_GEMINI_BASE_URL=` that loopback
  address. The operator's `agy.env` is never bound or handed to a sandbox.
- **Lifecycle**: the runner stops the proxy when the run ends, success or
  failure, and the proxy also exits on its own when the runner is gone (a
  killed tmux session, a `kill -9`), removing its socket. Each agy leg runs
  under the proxy's guard: if the proxy stops answering mid-leg, the leg is
  stopped at once and `harness_error` says the key proxy stopped, rather than
  agy retrying into a dead socket.
- **Backends**: bwrap and the container backend both carry a pinned bridge
  (`pinned_bridge=1`). A pinned agy run on a backend that does not declare it
  is refused by name before the clone; no fallback ever puts the key inside.

So a leg that leaks what it holds leaks a placeholder. Pinned egress still
reaches the internet and the LAN, as for every harness (see
`sandbox-backend-bwrap`); what it can no longer carry out is a spendable key.

**`--network sealed` works for agy**, and is its strongest posture: the
sandbox has no network at all, and the bridge to the proxy is its only way
out. Pinned stays the default, as for every harness. A preset or pipeline
agent on agy may say `network: sealed` the same way, and gets the same
bridge; for claude and codex seats that key is still refused.

## Models

`hydrogen`, `neon`, `carbon` — fast, middle, deep reasoning — are aliases for
`gemini-4-hydrogen`, `gemini-4-neon`, `gemini-4-carbon`, usable as `--model`,
in `--harness agy/neon`, and as pipeline tokens (`cneon-rcarbon`). **A model is
required**: without one `agy` would choose its own default, which is not a
Gemini 4 tier. Any other value is passed to `agy` verbatim, and `agy` exits
non-zero on a slug it does not know. The alias-to-slug map and the price table
are both in `fork-sandbox-lib.sh` (`FS_AGY_MODEL_SLUGS`, `FS_AGY_PRICES_JSON`),
and an `aliases.conf` line (`agy neon <slug>`) overrides the former.
`gemini-4-argon` is in no table (its place among the tiers and its price are
unknown); it still runs as a verbatim slug.

## Effort

The tier aliases map to **bare** slugs, while `agy models` lists only
effort-suffixed ones (`gemini-4-neon-low` … `-xhigh`, `gemini-4-carbon-low` …
`-high`, `gemini-4-hydrogen-low` … `-xhigh`). `agy` accepts the bare slug and
composes it with its own `--effort`: `--model gemini-4-neon --effort low` runs
as `gemini-4-neon-low` (checked with agy 1.5.21). Without `--effort`, `agy`
uses the tier's default. Not every tier offers every level (Carbon has no
`xhigh`); the level is passed through and `agy` refuses one its tier lacks.
Cost is the tier's per-token price whatever the effort.

An agy leg's effort comes from one of two places:

- **`--effort <level>`** (`low`, `medium`, `high`, `xhigh`, `max`) on an agy
  run: passed to the code leg as `--effort <level>`, with the same reach as
  `--effort` on claude (a review or maintain leg that shares the code seat's
  command shares it too). A value outside those five is refused before the
  clone. Over a preset, it replaces the code seat's `agy-args`.
- **A preset agent's `agy-args` key**, which takes only `--effort <level>`
  ([presets.md](presets.md#agents)). A `--pipeline` spec gives every agy
  review and maintain seat `agy-args: --effort high`, as it gives claude and
  codex seats their high effort; agy code and plan seats run at the default.

Every other `agy` flag is fixed by the launcher, so an agy seat's arguments
are checked once more when its command is built: anything but
`--effort <level>` stops the launch before the clone.

## What a leg runs

`agy --settings '{"modelProvider":"gemini"}' --model <slug> --output-format
stream-json --dangerously-skip-permissions [--effort <level>]`, with the
prompt on stdin (`-p`
takes its prompt as an argument, and a handoff can be any size). The sandbox is
the permission boundary, as for every harness.

The command is prefixed with `env AGY_CLI_DISABLE_AUTO_UPDATE=true`: otherwise
`agy` spawns a background self-update against its release server on every
start. Only the literal `true` switches it off.

Egress is pinned by default (sealed on request); the local backend has no
per-host list. Every model call goes to the proxy over the bridge: `agy` posts
to `/v1beta/models/<slug>:streamGenerateContent` under the
`GOOGLE_GEMINI_BASE_URL` it is given, and the proxy forwards to
`generativelanguage.googleapis.com` (`FS_AGY_EGRESS_HOSTS`) or the upstream
`agy.env` names. It reaches for sign-in hosts only when it has no key, which a
launch never allows. No telemetry switch has been found, so telemetry is not
allowed for at all; the leg does not need it.

## Results

`agy` **exits 0 when an action is soft-denied** and on several failures, so the
exit code proves nothing. A leg succeeded only if its stream's last `result`
event has `status` `SUCCESS`. A missing result, or any other status, is a failed
leg (`harness_error` in `summary.json` says which), whatever `agy` exited.

The result's usage feeds `usage`/`usage_source: agy` in `summary.json`, the
run log and per-leg records, and `agy: {status, num_turns, conversation_id}` is
added to `summary.json`. Cost is computed from the model's published price:
Neon, $3 / M input, $0.15 / M cached input, $15 / M output; Hydrogen and Carbon
have no price set, so their cost is null until one is known. Measured against
a live key, `input_tokens` excludes `cache_read_tokens` and `output_tokens`
already includes `thinking_tokens`, so the cost is input, cache reads and
output at their own rates, with thinking never added again
(`fs_agy_cost`).

## Refused, not degraded

`--refresh-at`/`--refresh-max` (claude-only: the threshold is measured by a
hook), `--session-state`/`--resume-session`/`--session-id` (the conversation
store is not bound or resumable yet; a later round would use
`--conversation <id>` with the id the summary records),
`--claude-args`/`--pi-args`/`--codex-args` and `--k8s`.
