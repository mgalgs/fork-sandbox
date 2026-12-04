#!/usr/bin/env python3
""":approved: Track sandboxed coder runs -- append, judge and query the run log.

Every fork-sandbox run ends by appending one JSON line to one fixed file,
~/.claude/sandbox-runs.jsonl: harness, model, exit code, commits, token
counts, cost, the orchestrator's task metadata (--task-meta at launch), and
a hash plus archived copy of the handoff -- the actual prompt. That is the
mechanical half of a record, and it fires from the generated runner on
every terminal state, so the log accumulates without anyone remembering to
write it.

The judgment half only the orchestrator knows, and only later: did the work
land? That is a second event, appended by hand after review, joined to the
run by the run directory's basename. Together the two halves make the
model+harness+prompt performance database this file is: which prompt shapes
survive contact with which models, stratified by task kind, difficulty and
size, so prompt templates can be iterated on and eventually dispatched to
match the task.

Like log-prompt-slip.py, this is deliberately boring: fixed log path, fixed
archive path, no output-path argument anywhere, so blanket approval hands
over nothing. `record` reads only run directories under the fork machinery's
own root.

Usage:
  sandbox-run-log.py list --days 14
  sandbox-run-log.py record --run-dir /var/tmp/claude-scratch/forks/claude-fork-sandbox.XXXXXX
  sandbox-run-log.py verdict claude-fork-sandbox.XXXXXX --outcome integrated \\
      --defects 1 --notes 'off-by-one in selection; fixed on integrate'
  sandbox-run-log.py show claude-fork-sandbox.XXXXXX
  sandbox-run-log.py stats --by model,task.kind

Events:
  run_end   appended by fork-sandbox.sh's runner when a run ends. Re-running
            a runner appends again; queries take the LAST run_end per run id.
  verdict   appended by the orchestrator after review. Also last-wins.

Provenance (source):
  Every run_end carries `source` -- where the run came from. The launcher's
  default is "fork-sandbox"; a run launched with
  FORK_SANDBOX_RUN_SOURCE=<token> (a token matching
  ^[a-z][a-z0-9-]{0,31}$, validated at launch) carries that token instead.
  The marker is written by the launching shell into the run directory, which
  is never bound into the sandbox, so it says where the run came from, not
  what the run claimed. "test" is what a test suite's fixture runs declare,
  so fabricated runs do not skew the harness/model numbers the stats exist
  for: list and stats exclude records whose source is exactly "test" by
  default, and say on stderr how many they dropped when they drop any.
  --include-tests shows them. show is unaffected: a test run displays
  exactly like any other run. Only "test" is hidden -- any other source
  value appears in the stats by default rather than vanishing silently.

Network (isolation):
  Every run_end carries `network` alongside `harness` -- `harness` names
  the binary (claude, pi, codex, agy), `network` says what it could reach
  (pinned | sealed). A record from before the two were split carries only
  harness="pi-local"; list, show and stats normalize that on read to
  harness="pi", network="sealed" -- the log file itself is never rewritten,
  so old rows keep their original bytes. Group on it directly: `stats --by
  network` answers the isolation question, and `stats --by harness` stops
  splitting one binary across two names.

Model endpoint (model_endpoint):
  Present only on a run whose every seat was pi with --network sealed: the
  self-hosted endpoint URL its legs talked to, --model-endpoint's value or
  model.env's MODEL_ENDPOINT, as agent-sandboxed reported it. null when the
  run never reported one. `stats --by model_endpoint` compares endpoints.

Agent kit (agent_kit):
  The extra skills the run was launched with (kit.env and --kit-skill), as a
  list of names; an empty list on a run with none. `stats --by agent_kit`
  groups on the names joined by spaces, so runs with the same kit share a
  row and a run with none reads "-".

Claude credential attribution (claude_credentials_source, claude_credentials_via):
  Present on a --harness claude run's record whenever the launcher resolved
  a credential override (absent on a default-Keychain/default-file run's
  older records, and never present for pi/codex). `claude_credentials_source`
  is the resolved path, or the literal "default". `claude_credentials_via`
  says how it was chosen: `flag` (--claude-credentials), `claude-env`
  (CLAUDE_CREDENTIALS in claude.env), `balance` (an operator-configured pool
  plus headroom hook -- see docs/credential-balancing.md), or `default`
  (today's default chain, no override). Never the token itself -- paths
  only. Group on it directly: `stats --by claude_credentials_via` answers
  how often a run rode the balancer versus a pin versus the default. With
  account profiles (docs/account-profiles.md) `profile` also appears: the
  profile's single credential, or its first after a crashed hook.

Claude credential cooldown (claude_credential_cooldown_until):
  Present only when a claude leg of the run died on a usage-limit error and
  the run's credential was put on a cooldown: the ISO UTC time the cooldown
  expires (the reset the error named, or 60 minutes when it named none).
  Until then the balancer offers that credential to no headroom hook -- see
  docs/credential-balancing.md.

Codex home cooldown (codex_cooldown_until):
  Present only when a codex leg of the run died on a codex usage-limit
  error and the codex home it ran under was put on a cooldown: the ISO UTC
  time it expires. A launch on that home until then prints a warning --
  see docs/credential-balancing.md, "Codex".

Account profile (account_profile, account_profile_via):
  Which account profile the run was billed under, and how it was chosen:
  `flag` (the profile holding --claude-credentials), `session` (the profile
  holding the launching Claude Code session's own login), `default`
  (DEFAULT_PROFILE), or `none` (no profiles.env, or a run that used no
  profile login; account_profile is then null or absent). A name, never
  token material. `stats --by account_profile` splits a fleet by owner.

Recommended --task-meta fields (documented here, enforced nowhere):
  kind                implement | fix | refactor | test | docs |
                      investigate | review | pr-review
  difficulty          1-5, the orchestrator's own assessment
  size                xs | s | m | l | xl -- expected scope
  prompt_template_id  a slug naming the handoff SHAPE (plan-heavy-v1,
                      spec-and-tests-v2). Coin one when trying a new shape,
                      then reuse it exactly, or the stats group on noise.
  stage, tags         free-form

The review loop (fork-sandbox.sh --review-loop N):
  review_loop  present only when the run used the flag. The whole loop, as
               the runner recorded it: `cap`, `ended` (approved | cap |
               no-progress | harness-error | skipped), `detail` for the last
               two, `coding_exit_code`, and `iterations` -- one object per
               review/fix pair with its findings count, each leg's exit
               code and cost, the branch head before and after, and the
               commits the fix leg added. `coding_exit_code` is the coding
               leg's own exit status (null in --review-only mode, where
               there is no coding leg), recorded but never dispositive --
               whether the branch holds commits past the base decides
               whether the loop runs at all, not whether that leg exited
               zero; a non-zero exit still gets the branch reviewed, with
               the review prompt told the session may be incomplete.
               `total_cost_usd` beside it is the run's implement leg plus
               every loop leg; `cost_usd` stays the implement leg alone.
               Group on it directly: `stats --by model,review_loop.ended`
               answers how often a model talks itself into an extra
               iteration, and the per-iteration costs say what that was
               worth.

The maintainer loop (fork-sandbox.sh --maintainer-loop N): the outer
sibling of the review loop, on its own model and harness, reading the
branch after the review loop ended.
  maintainer_loop  present only when the run used the flag. Same shape as
               review_loop -- `cap`, `maintainer_model`,
               `maintainer_harness`, `ended` (approved | cap | no-progress |
               harness-error | skipped), `detail`, `coding_exit_code` (same
               meaning as review_loop's), and `iterations` with each
               maintainer/fix leg's exit code, cost, heads and the commits
               the fix leg added. A fix leg's commits go to the
               maintainer's next iteration, never to the review loop.
               Group on it directly: `stats --by model,maintainer_loop.ended`

The tidy-history leg (fork-sandbox.sh's "tidy" block, attached to the
maintain step -- not a flag of its own): runs once, after every other leg,
only when the pipeline's last step is a maintain step that just approved.
  tidy           present whenever the pipeline has a maintain step
               anywhere, same as the loops above; absent, not null, on a
               pipeline with none (the leg has nothing to attach to). On a
               pipeline that does have one, this key is never missing even
               when the leg itself never ran, with `ended: "skipped"` for
               that case. `ended` is one of `accepted` (the rewrite
               replaced the approved history), `unchanged` (the leg left
               the branch exactly as approved -- a valid outcome, not a
               failure), `discarded` (the rewrite failed one of the
               runner's own checks -- content identity, staying on the
               base, no invented trailers -- and the approved history was
               restored -- a leg that ran out of its wall-clock limit is
               discarded the same way) or `skipped` (the maintain step was
               not last, it did not approve, the run was read-only, or a
               stop was requested) -- `detail` says which. `head_approved`
               and `head_after` are the shas the runner compared; `cost_usd`
               and `usage` are already folded into `total_cost_usd` the same
               way every other loop leg's are. Group on it directly:
               `stats --by tidy.ended` answers how often a tidy leg actually
               reshapes a branch versus leaving it alone or getting
               discarded.

Context refresh (fork-sandbox.sh --refresh-at, on by default at 0.5 on the
claude harness):
  refresh        how the run's context-refresh chain ended: `none` (disabled,
                 or any harness but claude), `empty-outbox` (a coding leg
                 ended with no hand-off waiting -- the ordinary ending,
                 whether or not any continuation ran), `cap` (--refresh-max
                 legs ran and a hand-off was still waiting), `no-handoff`
                 (a leg was nudged and ended its turn without writing one),
                 `leg-error` (a continuation leg exited non-zero -- a crash,
                 not an ordinary ending; see `continuations[].exit`), or
                 `stalled` (a continuation leg, other than the first, left a
                 hand-off without moving the branch or writing to its
                 outbox -- the chain ends rather than chasing a leg that is
                 not making progress; see
                 `handoff-stalled-N.md` in the run record).
                 Present on every claude run made after this field existed,
                 even one that never came near its threshold -- readers
                 comparing against `none` do not also need to check for a
                 missing key.
  continuations  one object per continuation leg the run actually made --
                 `leg` (2 for the first, matching leg 1 being the implement
                 leg), `exit`, `cost_usd`, `usage`, `handoff` (the
                 <run-id>/handoff-N.md record its prompt was built from) and
                 `handoff_stale` (true when that record predated the clone's
                 last commit at the time this leg's prompt was built).
                 Empty for a run that never refreshed. `total_cost_usd`
                 folds every continuation's cost in beside the review loop's;
                 `cost_usd` stays the implement leg alone. Group on it
                 directly: `stats --by model,refresh` says how often a model
                 needs to refresh itself at all, and the per-leg costs in
                 `continuations` say what each extra session was worth.

The prompt overlay (fork-sandbox.sh --prompts-dir, or a machine's default
~/.config/fork-sandbox/prompts):
  prompt_overlay  present only when a run applied one, to at least one leg.
                  `dir` is the source directory and `rev` its git HEAD --
                  suffixed `-dirty` if its working tree had uncommitted
                  changes, or null if it is not a git repo at all -- both
                  facts about the run, not about any one leg. `legs` holds
                  one key per leg that actually got a fragment --
                  `implement`, `review`, `fix` -- each an object with
                  `fragments` (the relative paths that matched, in the order
                  they were composed) and `sha256` (a fingerprint of their
                  concatenated bytes). A leg that matched nothing is absent
                  from `legs` entirely; a run with --review-loop unset never
                  has `review` or `fix` keys, since those legs never ran.
                  This ships no fragment content of its own; see
                  docs/prompt-overlays.md. Group on it directly: `stats --by
                  model,prompt_overlay.rev` says which prompt revision a
                  model's outcomes actually came from, and `stats --by
                  prompt_overlay.legs.fix.sha256` narrows to the fix leg
                  alone.

The composed pipeline (fork-sandbox.sh --preset, when the preset composes
more than one action): the full algorithm for the fields below --
canonical serialization, the shortname's letter table and slug fallback,
and why grouping must never use the shortname or the preset name -- lives
in docs/presets.md; this is only the field reference.
  composition        the canonical grouping key: pipeline.json's `steps`
                      array, normalized and key-sorted, so a preset
                      renamed or copied to a new file still groups with
                      its old runs. Present only when the run wrote a
                      pipeline.json, i.e. only for a --preset run -- a
                      flag-driven run has neither this nor
                      composition_short.
  composition_short   a best-effort display name built from the same
                      steps -- display only, never a grouping key. `stats
                      --by composition` is special-cased to key on
                      `composition` and print `composition_short` in the
                      cell, so grouping stays collision-free while the
                      table stays readable. Never group on
                      composition_short or on the preset name instead --
                      see docs/presets.md for why a collision there
                      silently merges two different compositions.
  steps               present only when the run wrote at least one
                      step-<K>-loop.json -- a composed run's per-step loop
                      records, ordered by step ascending, each the parsed
                      loop record plus `step` (K) and `action` (`review`
                      or `maintain`, read from pipeline.json since the
                      loop record's own fields do not distinguish them).
                      A composed run has `steps` and no
                      review_loop/maintainer_loop; a legacy-shaped run has
                      the reverse -- never both.

Verdict outcomes:
  integrated             merged as-is, or with trivial touch-ups
  integrated-with-fixes  merged after this session fixed real defects
  rescued                the run died; work recovered from the clone and used
  rejected               discarded; the task was redone or relaunched
  abandoned              the task itself was dropped
"""

import argparse
import datetime as dt
import fcntl
import hashlib
import json
import math
import os
import re
import statistics
import sys

# One fixed file and fixed archive dirs. Not arguments, on purpose: with no
# output path there is nothing to aim somewhere else.
LOG = os.path.expanduser("~/.claude/sandbox-runs.jsonl")
ARCHIVE_DIR = os.path.expanduser("~/.claude/sandbox-handoffs")
QUOTA_DIR = os.path.expanduser("~/.claude/codex-quota")

# `record` reads files a run left behind, so its one path argument must be a
# run directory the fork machinery itself created -- the same boundary
# fork-sandbox.sh enforces for what it stages. Anything else is refused.
FORKS_ROOT = "/var/tmp/claude-scratch/forks"
RUN_DIR_PREFIX = "claude-fork-sandbox."

# A run's provenance token (fork-sandbox.sh's FORK_SANDBOX_RUN_SOURCE,
# written to <run-dir>/run-source at launch). A token, not free text: it
# ends up in the durable log and is grouped on in stats.
RUN_SOURCE_RE = re.compile(r"[a-z][a-z0-9-]{0,31}")

# The one source value that list and stats exclude by default -- test
# suites' fixture runs, so they do not skew the operator's performance
# stats. Deliberately an exact value, not "anything but fork-sandbox":
# a future source must appear in the stats by default rather than vanish
# silently.
TEST_SOURCE = "test"

OUTCOMES = [
    "integrated",
    "integrated-with-fixes",
    "rescued",
    "rejected",
    "abandoned",
]

# Fields lifted verbatim from summary.json into a run_end record.
SUMMARY_FIELDS = [
    "mode",
    "harness",
    "harness_version",
    "network",
    "model",
    "model_endpoint",
    "image",
    "image_source",
    "usage_source",
    "branch",
    "origin_repo",
    "no_repo",
    "base_sha",
    "agent_kit",
    "exit_code",
    "harness_error",
    "commits",
    "commits_list",
    "fetched",
    "branch_removed",
    "cost_usd",
    "total_cost_usd",
    "refresh",
    "report_from",
    "continuations",
    "usage",
    "started_at",
    "ended_at",
    "duration_seconds",
    "claude_credentials_source",
    "claude_credentials_via",
    "claude_credential_cooldown_until",
    "codex_cooldown_until",
    "account_profile",
    "account_profile_via",
    "end_reason",
    "leg_retries",
    "uncommitted_files",
    "uncommitted_files_list",
    "tidy",
]


def die(msg):
    print(f"sandbox-run-log: error: {msg}", file=sys.stderr)
    sys.exit(1)


def now_iso():
    return dt.datetime.now().astimezone().isoformat(timespec="seconds")


def epoch_iso(epoch):
    return dt.datetime.fromtimestamp(epoch).astimezone().isoformat(
        timespec="seconds"
    )


def _sanitize_non_finite(obj):
    # A pod-reported number can survive summary.json as something that
    # LOOKS like a legal JSON number -- 1e1000 parses to a plain Python
    # float, since jq itself never normalizes a literal it does not
    # touch -- but is not finite. json.dumps below would otherwise emit
    # it as the bareword Infinity/-Infinity/NaN, which is not valid JSON
    # and breaks every reader of sandbox-runs.jsonl that expects one.
    # Recurse through the whole record once, here, rather than trust every
    # call site to have already caught this upstream.
    if isinstance(obj, float):
        return obj if math.isfinite(obj) else None
    if isinstance(obj, dict):
        return {k: _sanitize_non_finite(v) for k, v in obj.items()}
    if isinstance(obj, list):
        return [_sanitize_non_finite(v) for v in obj]
    return obj


def append(rec):
    rec = _sanitize_non_finite(rec)
    # allow_nan=False turns a non-finite value that slipped past the
    # sanitizer above (a bug, not an expected path) into a loud exception
    # here rather than a quietly-written line of invalid JSON -- the
    # record is lost either way, but the loud failure cannot be mistaken
    # for a healthy append the way a malformed line on disk can.
    line = json.dumps(rec, separators=(",", ":"), allow_nan=False)
    # A fresh machine has no ~/.claude yet -- the other archive writes in
    # cmd_record happen to create it as a side effect when they run, but
    # each of those is conditional (no preset.json, no handoff.md, no
    # codex-sessions dir) and this one is not, so it cannot rely on them.
    os.makedirs(os.path.dirname(LOG), exist_ok=True)
    # Concurrent runs end concurrently; an exclusive lock keeps two appends
    # from interleaving mid-line.
    with open(LOG, "a", encoding="utf-8") as f:
        fcntl.flock(f, fcntl.LOCK_EX)
        f.write(line + "\n")


def read_log():
    if not os.path.exists(LOG):
        return []
    recs = []
    bad = 0
    with open(LOG, encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if not line:
                continue
            try:
                recs.append(json.loads(line))
            except json.JSONDecodeError:
                bad += 1
    if bad:
        print(f"sandbox-run-log: skipped {bad} unparsable line(s) in {LOG}",
              file=sys.stderr)
    return recs


def normalize_network(rec):
    """A run_end recorded before harness and network were split carries
    harness="pi-local" and no network key at all. Normalize that shape on
    read only -- never rewrite the log file, which is append-only -- so
    harness always means the binary and network always means what the run
    could reach: `stats --by harness` stops splitting one binary across two
    names, and `stats --by network` answers the isolation question for old
    and new records alike."""
    if rec.get("harness") == "pi-local" and "network" not in rec:
        rec["harness"] = "pi"
        rec["network"] = "sealed"
    return rec


def merged_runs(recs):
    """One dict per run id: the last run_end, with the last verdict (if any)
    attached under 'verdict'. Ordered by appearance in the log."""
    runs = {}
    verdicts = {}
    for rec in recs:
        rid = rec.get("run_id")
        if not rid:
            continue
        if rec.get("event") == "run_end":
            runs[rid] = normalize_network(dict(rec))
        elif rec.get("event") == "verdict":
            verdicts[rid] = rec
    for rid, v in verdicts.items():
        if rid in runs:
            runs[rid]["verdict"] = v
    return runs


def get_path(rec, path):
    cur = rec
    for part in path.split("."):
        if isinstance(cur, dict):
            cur = cur.get(part)
        else:
            return None
    return cur


def parse_ts(rec):
    try:
        return dt.datetime.fromisoformat(rec.get("ts") or "")
    except ValueError:
        return None


def load_json_file(path):
    try:
        with open(path, encoding="utf-8") as f:
            return json.load(f)
    except (OSError, json.JSONDecodeError):
        return None


def load_run_env(path):
    """run.env is key=value, one per line; the FIRST match for a key wins,
    matching fork-sandbox-status.sh's convention."""
    env = {}
    try:
        with open(path, encoding="utf-8") as f:
            for line in f:
                if "=" not in line:
                    continue
                k, _, v = line.partition("=")
                env.setdefault(k.strip(), v.rstrip("\n"))
    except OSError:
        pass
    return env


# The canonical composition key (docs/presets.md 3b): the compact,
# key-sorted JSON serialization of pipeline.json's `steps` array, after
# normalizing every step to exactly these keys, present always even when
# null. JSON, not a punctuation-joined string, because a model id can
# legitimately contain both "/" (OpenRouter) and ":" (ollama-style tags),
# so any separator collides with some model id already using it.
PIPELINE_STEP_KEYS = ("action", "harness", "model", "repeat", "network", "fix")
PIPELINE_FIX_KEYS = ("harness", "model", "repeat")

# The shortname's registered model-id letter table (docs/presets.md 3c) --
# matched case-insensitively as a substring of the model id, first hit
# wins. A model that hits none of these falls back to a slug, which is
# what flips on the shortname's collision-warning hash suffix.
# Registered model aliases, spelled out rather than lettered. Single
# letters were tried and collided: sonnet took "s", so sol was given "l",
# and luna then wanted "l" too -- names that differ by an arbitrary
# leftover letter encode nothing. Actions are a closed set and keep their
# letters; models are an open set and get their name.
#
# Every name --pipeline's own MODELS table (fork-sandbox-pipeline-spec.py)
# can compile onto a seat belongs here too, or a spec using it displays
# under a slug-plus-hash name that does not parse back as a spec --
# test_model_aliases_cover_pipeline_spec_models below holds the two tables
# in step so a model added to one and not the other fails loudly.
MODEL_ALIASES = ("sonnet", "opus", "haiku", "fable", "terra", "sol", "luna", "astra",
                 "hydrogen", "neon", "carbon")
STAGE_LETTERS = {"code": "c", "review": "r", "maintain": "m", "plan": "p"}

STEP_LOOP_RE = re.compile(r"step-([0-9]+)-loop\.json")


def normalize_pipeline_step(step):
    """One step of pipeline.json's `steps` array, reduced to exactly the
    keys the canonical composition string (docs/presets.md 3b) is defined
    over. Any other key is dropped; every key here is always present, even
    when its value is null."""
    out = {}
    for k in PIPELINE_STEP_KEYS:
        v = step.get(k) if isinstance(step, dict) else None
        if k == "fix":
            v = {fk: v.get(fk) for fk in PIPELINE_FIX_KEYS} if isinstance(v, dict) else None
        out[k] = v
    return out


def composition_slug(model):
    """The shortname's fallback for a model id the letter table below does
    not recognize (docs/presets.md 3c): text after the last '/',
    lowercased, [a-z0-9] only, first 4 characters. A null model slugs to
    'x'."""
    if not model:
        return "x"
    text = model.rsplit("/", 1)[-1].lower()
    slug = "".join(ch for ch in text if ch in "abcdefghijklmnopqrstuvwxyz0123456789")
    return slug[:4] or "x"


def composition_model_token(model):
    """Returns (token, used_slug) for one step's model id -- used_slug is
    what triggers the shortname's hash suffix below.

    Matches a registered alias against the id's own separator-delimited
    segments, not as a bare substring: `gpt-5.6-terra` is [gpt, 5, 6,
    terra]. Substring matching would let a short alias hit inside an
    unrelated longer word, and segment matching costs nothing here."""
    if isinstance(model, str):
        segments = set(re.split(r"[^a-z0-9]+", model.lower()))
        for alias in MODEL_ALIASES:
            if alias in segments:
                return alias, False
    return composition_slug(model), True


def compute_composition(steps):
    """steps is pipeline.json's raw `steps` array. Returns (canonical,
    shortname) per docs/presets.md 3b/3c, or (None, None) when steps is
    not a usable array."""
    if not isinstance(steps, list):
        return None, None
    norm = [normalize_pipeline_step(s) for s in steps]
    canonical = json.dumps(norm, sort_keys=True, separators=(",", ":"))
    parts = []
    used_slug = False
    for step in norm:
        stage = STAGE_LETTERS.get(step["action"], "?")
        token, is_slug = composition_model_token(step["model"])
        used_slug = used_slug or is_slug
        repeat = step["repeat"] if isinstance(step["repeat"], int) else 1
        parts.append(f"{stage}{token}{repeat}")
    short = "-".join(parts)
    if used_slug:
        short += "-" + hashlib.sha256(canonical.encode("utf-8")).hexdigest()[:4]
    return canonical, short


def load_composed_steps(rd, pipeline_steps):
    """Every step-<K>-loop.json in a composed run dir (docs/presets.md 3e),
    ordered by K ascending, each with `step` (K) and `action` added.
    `action` comes from pipeline_steps[K-1] -- a composed maintain step's
    own loop record uses the review_model/review_harness field flavor, not
    maintainer_*, so the action cannot be inferred from the record's own
    field names. Empty for a legacy-shaped run, which writes
    review-loop.json/maintainer-loop.json instead."""
    found = []
    try:
        names = os.listdir(rd)
    except OSError:
        return []
    for name in names:
        m = STEP_LOOP_RE.fullmatch(name)
        if m:
            found.append((int(m.group(1)), name))
    found.sort()
    steps = []
    for k, name in found:
        rec = load_json_file(os.path.join(rd, name))
        if rec is None:
            continue
        rec = dict(rec)
        rec["step"] = k
        action = None
        if isinstance(pipeline_steps, list) and 0 <= k - 1 < len(pipeline_steps):
            step_def = pipeline_steps[k - 1]
            if isinstance(step_def, dict):
                action = step_def.get("action")
        rec["action"] = action
        steps.append(rec)
    return steps


def archive_codex_quota(run_dir, run_id):
    """Extract the first and last rate-limit row from each Codex rollout.

    When the CODING leg is itself codex, a run launched with --session-state
    redirects only that leg's rollout to the caller-supplied session-state
    directory instead of <run-dir>/codex-sessions -- every other codex leg
    (a --review-harness codex build, a preset fix/maintainer seat, or a
    review/fix/repeat-code leg that falls back to the coding command) still
    writes here. So such a run is not necessarily unarchived: if any of
    those other legs ran, this still finds rows and writes an archive, but
    it is PARTIAL -- missing the coding leg's own rate-limit history, the
    one a reader most wants, with nothing in the output to say so. (When
    the coding leg is claude, --session-state redirects claude's own
    transcript store instead and never touches codex-sessions, so this
    caveat does not apply -- the archive is complete whenever any codex leg
    ran.) The caller-supplied session-state
    directory is deliberately not read here: `cmd_record`'s whole boundary
    is that its one path argument is a run directory the fork machinery
    itself created, and a session-state directory is an arbitrary
    caller-supplied path outside it -- reading it would turn a
    blanket-approved tool into an arbitrary-file-read primitive. It is also
    durable and shared across runs by design, so any rollout found there
    cannot be attributed to this run id without guessing.
    """
    sessions_dir = os.path.join(run_dir, "codex-sessions")
    if not os.path.isdir(sessions_dir):
        return None

    rows = []
    for root, dirs, names in os.walk(sessions_dir):
        dirs.sort()
        for name in sorted(names):
            if not name.endswith(".jsonl"):
                continue
            path = os.path.join(root, name)
            first = last = None
            with open(path, "rb") as f:
                for raw_line in f:
                    try:
                        row = json.loads(raw_line)
                        payload = row.get("payload")
                        timestamp = row.get("timestamp")
                    except (AttributeError, UnicodeDecodeError, ValueError):
                        # A rollout log is not important enough to lose its
                        # enclosing run record over one corrupt line.
                        continue
                    if (not isinstance(payload, dict)
                            or "rate_limits" not in payload
                            or not isinstance(timestamp, str)):
                        continue
                    item = (timestamp, raw_line)
                    if first is None:
                        first = item
                    last = item
            if first is not None:
                rows.append(first)
                if last is not first:
                    rows.append(last)

    if not rows:
        return None
    rows.sort(key=lambda row: row[0])
    os.makedirs(QUOTA_DIR, exist_ok=True)
    dest = os.path.join(QUOTA_DIR, run_id + ".jsonl")
    with open(dest, "wb") as f:
        for _, raw_line in rows:
            # Iterating a file in binary mode yields its final line without a
            # trailing newline when the source does not end in one -- a
            # rollout log cut short by a crash or a quota-exhaustion kill is
            # exactly that. Writing it as-is would fuse it onto the row that
            # follows into one unparsable physical line. The newline is
            # JSONL framing, not row content, so adding a missing one does
            # not touch the verbatim-bytes promise the row's content keeps.
            if not raw_line.endswith(b"\n"):
                raw_line += b"\n"
            f.write(raw_line)
    return dest, len(rows)


def cmd_record(args):
    rd = os.path.realpath(args.run_dir)
    root = os.path.realpath(FORKS_ROOT)
    if os.path.dirname(rd) != root or not os.path.basename(rd).startswith(
        RUN_DIR_PREFIX
    ):
        die(
            f"--run-dir must name a {RUN_DIR_PREFIX}* directory directly "
            f"under {FORKS_ROOT} (got {rd}). This tool reads only what the "
            f"fork machinery wrote."
        )
    if not os.path.isdir(rd):
        die(f"run directory {rd} does not exist")
    run_id = os.path.basename(rd)

    rec = {
        "v": 1,
        "event": "run_end",
        "run_id": run_id,
        "ts": now_iso(),
        "source": "fork-sandbox",
    }

    # The launcher's provenance declaration, when the run dir carries it:
    # the token the launching shell put in FORK_SANDBOX_RUN_SOURCE,
    # written to run-source at launch. Same absence convention as
    # task-meta.json -- no file means the default. A marker that is
    # missing, unreadable, or off-pattern must NOT fail the record: warn
    # and fall back to the default, the way the preset archiving does.
    # Losing a whole run record because a marker file was garbage would
    # be a worse bug than a mislabeled source.
    run_source = os.path.join(rd, "run-source")
    if os.path.isfile(run_source) and not os.path.islink(run_source):
        try:
            with open(run_source, encoding="utf-8") as f:
                declared = f.read().strip()
        except (OSError, UnicodeDecodeError) as e:
            print(f"sandbox-run-log: run-source marker unreadable ({e}); "
                  f"keeping source 'fork-sandbox'", file=sys.stderr)
        else:
            if RUN_SOURCE_RE.fullmatch(declared):
                rec["source"] = declared
            else:
                print(f"sandbox-run-log: run-source marker {declared!r} "
                      f"does not match {RUN_SOURCE_RE.pattern}; keeping "
                      f"source 'fork-sandbox'", file=sys.stderr)
    elif os.path.exists(run_source) or os.path.islink(run_source):
        # Present but not a regular file we can trust (a symlink, a
        # directory): fall back with a warning, not silently.
        print("sandbox-run-log: run-source marker is not a regular file; "
              "keeping source 'fork-sandbox'", file=sys.stderr)

    summary = load_json_file(os.path.join(rd, "summary.json"))
    if summary:
        for k in SUMMARY_FIELDS:
            if k in summary:
                rec[k] = summary[k]
        if isinstance(summary.get("ended_at"), (int, float)):
            rec["ts"] = epoch_iso(summary["ended_at"])
    else:
        # summary.json is written by a jq that is allowed to fail; the run
        # is still worth a record. run.env and exit-code carry the basics.
        rec["summary_missing"] = True
        env = load_run_env(os.path.join(rd, "run.env"))
        for k in ("harness", "harness_version", "network", "model", "image",
                  "image_source", "branch",
                  "origin_repo", "base_sha", "claude_credentials_source",
                  "claude_credentials_via", "account_profile",
                  "account_profile_via"):
            if env.get(k):
                rec[k] = env[k]
        if env.get("no_repo") == "true":
            rec["no_repo"] = True
            rec["origin_repo"] = None
        if env.get("agent_kit"):
            rec["agent_kit"] = env["agent_kit"].split()
        try:
            with open(os.path.join(rd, "exit-code"), encoding="utf-8") as f:
                rec["exit_code"] = int(f.read().strip())
        except (OSError, ValueError):
            pass

    # --end-reason is only a gap-filler: a real summary.json already
    # supplies end_reason via SUMMARY_FIELDS above, so this is a no-op
    # whenever that happened and only takes effect on the no-summary path.
    if args.end_reason and "end_reason" not in rec:
        rec["end_reason"] = args.end_reason

    rec["task"] = load_json_file(os.path.join(rd, "task-meta.json"))

    # --review-loop's record, when the run had one: what the loop cost, how
    # many iterations it took and how it ended. No key at all when the file is
    # absent, which is every run launched without the flag and every run from
    # before it existed -- readers must not assume it is there.
    review_loop = load_json_file(os.path.join(rd, "review-loop.json"))
    if review_loop is not None:
        rec["review_loop"] = review_loop

    # --maintainer-loop's record, when the run had one: the outer tier's
    # cost, iterations and ending. Same absence convention: no key at all
    # when the file is absent, which is every run without the flag.
    maintainer_loop = load_json_file(os.path.join(rd, "maintainer-loop.json"))
    if maintainer_loop is not None:
        rec["maintainer_loop"] = maintainer_loop

    # The composed pipeline's identity (docs/presets.md 3b/3c), when the
    # run was launched with --preset: `composition` is the canonical,
    # collision-free grouping key; `composition_short` is a best-effort
    # display name that must never be grouped on. Same absence convention
    # as review_loop/maintainer_loop above -- no keys at all for a
    # flag-driven run, which writes no pipeline.json.
    pipeline = load_json_file(os.path.join(rd, "pipeline.json"))
    pipeline_steps = pipeline.get("steps") if isinstance(pipeline, dict) else None
    if pipeline_steps is not None:
        composition, composition_short = compute_composition(pipeline_steps)
        if composition is not None:
            rec["composition"] = composition
            rec["composition_short"] = composition_short

    # Every step-<K>-loop.json a composed run wrote (docs/presets.md 3e),
    # ordered by step ascending. Absent entirely for a legacy-shaped run,
    # which loaded into review_loop/maintainer_loop above instead -- a
    # record has `steps` xor review_loop/maintainer_loop, never both.
    composed_steps = load_composed_steps(rd, pipeline_steps)
    if composed_steps:
        rec["steps"] = composed_steps

    # The prompt overlay's provenance, when the run applied one: which
    # machine-local fragments, from where, at what rev (marked -dirty if the
    # prompts working tree had uncommitted changes when the run started, null
    # if the directory is not a git repo at all). No key at all when the run
    # had no prompts directory or nothing in it matched -- readers must not
    # assume it is there. See docs/prompt-overlays.md.
    prompt_overlay = load_json_file(os.path.join(rd, "prompt-overlay.json"))
    if prompt_overlay is not None:
        rec["prompt_overlay"] = prompt_overlay

    # The preset's provenance, when the run was launched with --preset: its
    # name, the machine-local file it came from and a hash of that file's
    # bytes at launch. Same absence convention -- no key at all when the run
    # used no preset. Group on it with e.g. `stats --by preset.name`. See
    # docs/presets.md.
    preset = load_json_file(os.path.join(rd, "preset.json"))
    if preset is not None:
        rec["preset"] = preset
        # The definition's bytes AS LAUNCHED, when the run dir carries them:
        # archive under the sha256 the record already records, so identical
        # definitions dedup for free and an edited preset's old epochs keep
        # resolving from the ledger alone. This never reads the live file in
        # the config dir -- record runs at run end, by which time the preset
        # may have been edited; the launch-time copy is the only source that
        # cannot race it.
        preset_yaml = os.path.join(rd, "preset.yaml")
        if os.path.isfile(preset_yaml) and not os.path.islink(preset_yaml):
            try:
                with open(preset_yaml, "rb") as f:
                    data = f.read()
                # A hand-crafted or corrupted preset.json may be any JSON
                # value: keep this read inside the guard so a missing or
                # non-string sha256 skips the archive, not the record.
                # And the recorded sha256 must identify the bytes about to
                # be filed: archiving under a hash the data does not have
                # would make the ledger key a lie, so warn and skip.
                if hashlib.sha256(data).hexdigest() != rec["preset"]["sha256"]:
                    raise ValueError(
                        "preset.yaml does not match the recorded sha256")
                dest = os.path.join(
                    ARCHIVE_DIR, "presets",
                    rec["preset"]["sha256"] + ".yaml")
                os.makedirs(os.path.dirname(dest), exist_ok=True)
                # A second run of the same definition is a no-op: the key
                # is the hash, so its existence is the dedup.
                if not os.path.exists(dest):
                    with open(dest, "wb") as f:
                        f.write(data)
                rec["preset"]["archive"] = dest
            except (OSError, KeyError, TypeError, ValueError) as e:
                print(f"sandbox-run-log: preset not archived: {e}",
                      file=sys.stderr)
        else:
            # An older run dir: provenance recorded, definition gone.
            print("sandbox-run-log: preset not archived: no preset.yaml "
                  "in the run directory", file=sys.stderr)

    # The handoff is the prompt, and the run dir it lives in gets deleted
    # after review -- archive it, so prompt iteration has the actual text to
    # study, and hash it, so identical prompts are identifiable.
    handoff = os.path.join(rd, "handoff.md")
    if os.path.isfile(handoff) and not os.path.islink(handoff):
        try:
            with open(handoff, "rb") as f:
                data = f.read()
            rec["handoff_sha256"] = hashlib.sha256(data).hexdigest()
            rec["handoff_bytes"] = len(data)
            os.makedirs(ARCHIVE_DIR, exist_ok=True)
            dest = os.path.join(ARCHIVE_DIR, run_id + ".md")
            with open(dest, "wb") as f:
                f.write(data)
            rec["handoff_archive"] = dest
        except OSError as e:
            print(f"sandbox-run-log: handoff not archived: {e}",
                  file=sys.stderr)

    # Codex's private rollout logs are deleted with the run directory, but
    # their rate-limit rows are the only quota record. Keep just the first
    # and last row from each rollout: enough to show each leg's spend without
    # preserving the transcripts or making storage grow with turn count.
    try:
        quota_archive = archive_codex_quota(rd, run_id)
        if quota_archive is not None:
            rec["codex_quota_archive"], rec["codex_quota_rows"] = quota_archive
    except (OSError, UnicodeDecodeError, ValueError) as e:
        print(f"sandbox-run-log: Codex quota not archived: {e}",
              file=sys.stderr)

    append(rec)
    harness = rec.get("harness") or "?"
    model = rec.get("model") or "?"
    exit_code = rec.get("exit_code")
    commits = rec.get("commits")
    print(
        f"sandbox-run-log: recorded {run_id} "
        f"({harness}/{model}, "
        f"exit {exit_code if exit_code is not None else '?'}, "
        f"{commits if commits is not None else '?'} commit(s))"
    )


def cmd_verdict(args):
    runs = merged_runs(read_log())
    if args.run_id not in runs:
        print(
            f"sandbox-run-log: warning: no run_end for '{args.run_id}' in the "
            f"log; appending the verdict anyway (the join is by id)",
            file=sys.stderr,
        )
    elif runs[args.run_id].get("verdict"):
        prev = runs[args.run_id]["verdict"].get("outcome")
        print(
            f"sandbox-run-log: note: replacing earlier verdict '{prev}' "
            f"(queries take the last one)",
            file=sys.stderr,
        )
    rec = {
        "v": 1,
        "event": "verdict",
        "run_id": args.run_id,
        "ts": now_iso(),
        "outcome": args.outcome,
    }
    if args.defects is not None:
        rec["defects"] = args.defects
    if args.retries is not None:
        rec["retries"] = args.retries
    if args.notes:
        rec["notes"] = args.notes
    append(rec)
    print(f"sandbox-run-log: {args.run_id} -> {args.outcome}")


def apply_filters(runs, args):
    out = []
    excluded_tests = 0
    since = None
    if getattr(args, "days", None):
        since = dt.datetime.now().astimezone() - dt.timedelta(days=args.days)
    if getattr(args, "since", None):
        since = dt.datetime.fromisoformat(args.since).astimezone()
    for rec in runs.values():
        if since:
            ts = parse_ts(rec)
            if ts is None or ts < since:
                continue
        if args.harness and rec.get("harness") != args.harness:
            continue
        if args.model and args.model not in (rec.get("model") or ""):
            continue
        if args.kind and get_path(rec, "task.kind") != args.kind:
            continue
        if args.template and get_path(
            rec, "task.prompt_template_id"
        ) != args.template:
            continue
        if args.outcome and get_path(rec, "verdict.outcome") != args.outcome:
            continue
        # Only the exact value "test" is hidden -- a test suite's fixture
        # runs, kept out of the operator's performance stats. Deliberately
        # not "anything but fork-sandbox": a future source value must
        # appear in the stats by default rather than vanish silently. show
        # does not filter at all; per-run inspection is unaffected.
        if rec.get("source") == TEST_SOURCE \
                and not getattr(args, "include_tests", False):
            excluded_tests += 1
            continue
        out.append(rec)
    out.sort(key=lambda r: r.get("ts", ""))
    if excluded_tests:
        # A bounded result says what it dropped: silent exclusion reads as
        # "covered everything" when it did not. stderr, so a piped list
        # stays machine-readable on stdout.
        print(f"sandbox-run-log: {excluded_tests} test run(s) excluded; "
              f"pass --include-tests to include them", file=sys.stderr)
    return out


def fmt_tok(n):
    if n is None:
        return "-"
    if n >= 1_000_000:
        return f"{n / 1_000_000:.1f}M"
    if n >= 1000:
        return f"{n / 1000:.0f}k"
    return str(n)


def cmd_list(args):
    rows = apply_filters(merged_runs(read_log()), args)
    if not rows:
        print("no matching runs")
        return
    hdr = ("RUN", "DATE", "HARNESS", "MODEL", "KIND", "DIF", "EXIT",
           "CMTS", "IN", "OUT", "COST", "OUTCOME")
    table = [hdr]
    for r in rows:
        model = (r.get("model") or "-").rsplit("/", 1)[-1]
        ts = (r.get("ts") or "")[:10]
        usage = r.get("usage") or {}
        cost = r.get("cost_usd")
        # r.get(k, "-") only falls back when the key is ABSENT -- a key
        # present with a JSON null (exit_code and commits both go through
        # this once undecidable, see cmd_collect) comes back as None, and
        # str(None) is the four-character string "None". r.get(k) with no
        # default returns None either way, so a single "is not None" check
        # covers both "absent" and "present-and-null" as "-".
        exit_code = r.get("exit_code")
        commits = r.get("commits")
        table.append((
            (r.get("run_id") or "?")[:30],
            ts,
            r.get("harness") or "-",
            model[:24],
            str(get_path(r, "task.kind") or "-"),
            str(get_path(r, "task.difficulty") or "-"),
            str(exit_code) if exit_code is not None else "-",
            str(commits) if commits is not None else "-",
            fmt_tok(usage.get("input_tokens")),
            fmt_tok(usage.get("output_tokens")),
            f"${cost:.4f}" if isinstance(cost, (int, float)) else "-",
            str(get_path(r, "verdict.outcome") or "-"),
        ))
    widths = [max(len(row[i]) for row in table) for i in range(len(hdr))]
    for row in table:
        print("  ".join(cell.ljust(w) for cell, w in zip(row, widths)).rstrip())
    print(f"\n{len(rows)} run(s)")


def cmd_show(args):
    runs = merged_runs(read_log())
    if args.run_id not in runs:
        die(f"no run_end for '{args.run_id}' in {LOG}")
    print(json.dumps(runs[args.run_id], indent=2))


def dim_text(v):
    """A stats grouping value as text: a list (agent_kit) is its members
    joined by spaces, so runs with the same set share a group; an empty
    list and a missing value both read as "-"."""
    if isinstance(v, list):
        v = " ".join(str(x) for x in v) or None
    return str(v) if v is not None else "-"


def cmd_stats(args):
    rows = apply_filters(merged_runs(read_log()), args)
    if not rows:
        print("no matching runs")
        return
    dims = [d.strip() for d in args.by.split(",") if d.strip()]
    groups = {}
    for r in rows:
        key = tuple(dim_text(get_path(r, d)) for d in dims)
        groups.setdefault(key, []).append(r)

    hdr = tuple(d.upper() for d in dims) + (
        "RUNS", "EXIT0", "DIED", "LANDED", "REJ", "NOVERD",
        "MED-IN", "MED-OUT", "COST")
    table = [hdr]
    landed_set = {"integrated", "integrated-with-fixes", "rescued"}
    for key in sorted(groups):
        rs = groups[key]
        # `composition` is grouped on its canonical value (the dict key
        # above) but DISPLAYED as composition_short -- printing the
        # canonical value would make the table unreadable, and grouping on
        # the shortname instead would silently merge distinct compositions
        # (docs/presets.md 3d). If a group's rows disagree on their
        # shortname (they should not), print the first by sort order
        # rather than inventing a merged label.
        display_key = tuple(
            (sorted({str(get_path(r, "composition_short"))
                     if get_path(r, "composition_short") is not None
                     else "-" for r in rs})[0]
             if d == "composition" else k)
            for d, k in zip(dims, key)
        )
        exit0 = sum(1 for r in rs if r.get("exit_code") == 0)
        died = sum(
            1 for r in rs
            if isinstance(r.get("exit_code"), int) and r["exit_code"] != 0
        )
        outcomes = [get_path(r, "verdict.outcome") for r in rs]
        landed = sum(1 for o in outcomes if o in landed_set)
        rej = sum(1 for o in outcomes if o in ("rejected", "abandoned"))
        noverd = sum(1 for o in outcomes if o is None)
        ins = [get_path(r, "usage.input_tokens") for r in rs]
        ins = [i for i in ins if isinstance(i, (int, float))]
        outs = [get_path(r, "usage.output_tokens") for r in rs]
        outs = [o for o in outs if isinstance(o, (int, float))]
        costs = [r.get("cost_usd") for r in rs
                 if isinstance(r.get("cost_usd"), (int, float))]
        table.append(display_key + (
            str(len(rs)),
            str(exit0),
            str(died),
            str(landed),
            str(rej),
            str(noverd),
            fmt_tok(statistics.median(ins)) if ins else "-",
            fmt_tok(statistics.median(outs)) if outs else "-",
            f"${sum(costs):.4f}" if costs else "-",
        ))
    widths = [max(len(row[i]) for row in table) for i in range(len(hdr))]
    for row in table:
        print("  ".join(cell.ljust(w) for cell, w in zip(row, widths)).rstrip())
    print(f"\n{len(rows)} run(s); LANDED = integrated, integrated-with-fixes "
          f"or rescued; DIED = exit != 0")


def add_filter_args(p):
    p.add_argument("--harness", help="exact harness name")
    p.add_argument("--model", help="substring of the model id")
    p.add_argument("--kind", help="task.kind, exact")
    p.add_argument("--template", help="task.prompt_template_id, exact")
    p.add_argument("--outcome", choices=OUTCOMES, help="verdict outcome")
    p.add_argument("--days", type=int, help="only runs from the last N days")
    p.add_argument("--since", help="only runs since YYYY-MM-DD")
    p.add_argument("--include-tests", action="store_true",
                   help="include records whose source is 'test' "
                        "(excluded by default)")


def main():
    ap = argparse.ArgumentParser(
        description=__doc__.split("\n", 1)[0].replace(":approved: ", ""),
    )
    sub = ap.add_subparsers(dest="cmd", required=True)

    p = sub.add_parser("record",
                       help="append a run_end record from a run directory")
    p.add_argument("--run-dir", required=True,
                   help=f"a {RUN_DIR_PREFIX}* directory under {FORKS_ROOT}")
    p.add_argument("--end-reason", choices=["stopped", "stop-timeout", "salvaged",
                                            "services-unavailable", "services-failed"],
                   help="end_reason to record when the run left no "
                        "summary.json to read one from")
    p.set_defaults(func=cmd_record)

    p = sub.add_parser("verdict",
                       help="append the orchestrator's post-review judgment")
    p.add_argument("run_id", help="the run directory's basename")
    p.add_argument("--outcome", required=True, choices=OUTCOMES)
    p.add_argument("--defects", type=int,
                   help="defects found in review/integration")
    p.add_argument("--retries", type=int,
                   help="extra rounds this task needed after this run")
    p.add_argument("--notes", help="free-form: what happened, what was fixed")
    p.set_defaults(func=cmd_verdict)

    p = sub.add_parser("list", help="one line per run, newest last")
    add_filter_args(p)
    p.set_defaults(func=cmd_list)

    p = sub.add_parser("show", help="the full merged record for one run")
    p.add_argument("run_id")
    p.set_defaults(func=cmd_show)

    p = sub.add_parser("stats", help="grouped success/cost/token stats")
    p.add_argument("--by", default="harness,model",
                   help="comma list of record paths to group by "
                        "(default: harness,model; e.g. model,task.kind or "
                        "task.prompt_template_id)")
    add_filter_args(p)
    p.set_defaults(func=cmd_stats)

    args = ap.parse_args()
    args.func(args)


if __name__ == "__main__":
    main()
