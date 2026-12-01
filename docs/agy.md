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
   `GOOGLE_GEMINI_BASE_URL` may also be set there, to point `agy` at another
   endpoint. Nothing else may be: the launcher refuses an `agy.env` that sets
   any other key, and refuses a missing file or a missing key **before the
   clone**, naming the file.

**Never the operator's Google login.** Using a consumer Antigravity sign-in
from a third-party harness can get the account suspended, so no OAuth token,
keyring entry or ADC file is ever bound or passed: the sandbox's `$HOME` is a
fresh directory with no `~/.gemini`, and the provider is chosen for the one
session with `--settings '{"modelProvider":"gemini"}'`, which writes nothing.

As with pi's OpenRouter key, **the API key is visible to the leg** on a local
run. That is accepted, and on a local run nothing mitigates it: pinned egress
cuts off tunnels, VPNs and bridges, but the internet and the LAN stay reachable
(see `sandbox-backend-bwrap`), so the leg could send the key anywhere. A later
cluster round will use a per-run proxy through `GOOGLE_GEMINI_BASE_URL`
instead.

## Models

`hydrogen`, `neon`, `carbon` — fast, middle, deep reasoning — are aliases for
`gemini-4-hydrogen`, `gemini-4-neon`, `gemini-4-carbon`, usable as `--model`,
in `--harness agy/neon`, and as pipeline tokens (`cneon-rcarbon`). **A model is
required**: without one `agy` would choose its own default, which is not a
Gemini 4 tier. Any other value is passed to `agy` verbatim, and `agy` exits
non-zero on a slug it does not know. The alias-to-slug map and the price table
are both in `fork-sandbox-lib.sh` (`FS_AGY_MODEL_SLUGS`, `FS_AGY_PRICES_JSON`),
and an `aliases.conf` line (`agy neon <slug>`) overrides the former.

## What a leg runs

`agy --settings '{"modelProvider":"gemini"}' --model <slug> --output-format
stream-json --dangerously-skip-permissions`, with the prompt on stdin (`-p`
takes its prompt as an argument, and a handoff can be any size). The sandbox is
the permission boundary, as for every harness.

The command is prefixed with `env AGY_CLI_DISABLE_AUTO_UPDATE=true`: otherwise
`agy` spawns a background self-update against its release server on every
start. Only the literal `true` switches it off.

Egress is the ordinary pinned mode; the local backend has no per-host list.
With an API key `agy` needs only `generativelanguage.googleapis.com`
(`FS_AGY_EGRESS_HOSTS`): it posts to `/v1beta/models/<slug>:streamGenerateContent`
there, or under `GOOGLE_GEMINI_BASE_URL` when that is set. It reaches for
sign-in hosts only when it has no key, which a launch never allows. No
telemetry switch has been found, so telemetry is not allowed for at all; the
leg does not need it.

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
`--conversation <id>` with the id the summary records), `--effort`,
`--claude-args`/`--pi-args`/`--codex-args`, `--network sealed` and `--k8s`.
