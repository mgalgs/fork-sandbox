#!/usr/bin/env python3
"""Parse and validate fork-sandbox's fleet file and persona frontmatter, for
fork-sandbox-fleet.sh.

Usage: fork-sandbox-fleet-parse.py check <fleet-file> <label> <personas-dir>
       fork-sandbox-fleet-parse.py dump <fleet-file> <label>
       fork-sandbox-fleet-parse.py frontmatter <persona-file> <label>

"all" (the built-in @all list) and "operator" (the human operator's mail
address -- see docs/agent-mail.md) are always-reserved names: no agent or
list may be defined with either, on either side of the agents/lists
divide, so neither can resolve as a fleet seat.

A fleet file is a YAML mapping of `agents` (name -> optional persona/
harness/model/network/thinking/description/wake-on-cc/refresh-at/triage/
preset/handler/command/services/protocol overrides), `lists` (name -> `members`, a list of
agent names), and an optional top-level `triage` block (harness/model for
the wake classifier's own sandbox seat -- absent means triage is off
fleet-wide. No `network` field: the classifier's own launch path fixes
its network by harness -- sealed for pi, pinned for claude -- with
nothing in the fleet file left to override it), and an optional top-level
`budget-reserve` block (`spawns`, a positive integer, and `agents`, a
non-empty list of declared agent names: the last `spawns` spawns of a
thread's budget are held back for those seats -- see
fork-sandbox-postmaster.sh. Absent means no reserve. Both keys are
required, and `agents` may name neither a list nor a reserved name).
A persona file is markdown with an optional YAML frontmatter block
(delimited by `---` lines) carrying the same per-agent seat keys plus
`description`, EXCEPT `handler`/`command` -- a handler seat is host
config (see below), not content, so those two are fleet.yaml-only and
refused (as unknown keys) in frontmatter; the body is opaque to this
script.

`handler: exec` marks an agent as a deterministic script seat rather
than an LLM seat: `command` (a bare name, resolved host-side against the
operator's handlers directory -- see fork-sandbox-postmaster.sh) is then
required, and none of `harness`/`model`/`network`/`thinking`/`triage`/
`persona`/`refresh-at`/`preset`/`protocol` may be set on the same agent -- in
fleet.yaml or in that agent's own `<name>.md` frontmatter alike --
since those tune an LLM seat, which a handler is not. `handler`, when present, is
always the literal string `exec`; nothing else validates.

`preset` names a `~/.config/fork-sandbox/presets/<name>.yaml` (see
docs/presets.md and fork-sandbox.sh's own `--preset` flag) that the
postmaster passes to the seat's spawn -- a bare name only, same shape
as a discoverer id (`^[a-z0-9][a-z0-9_-]*$`, underscores allowed, unlike
an agent/list name), never a path or a `.yaml` suffix. Existence of the
named preset file is checked bash-side (fork-sandbox-fleet.sh's `check`),
against the same presets directory `--preset` itself resolves against --
this script only validates the name's shape.

`backend`, `endpoint` and `grant` are fleet.yaml-only (absent from
FRONTMATTER_FIELDS, so a persona setting any of them is refused as an
unknown key -- a seat must not know its own backend). `backend` is
`local` (the default when absent -- not written by this parser, see the
no-defaulting rule above) or `k8s`. `endpoint` and `grant` are valid only
alongside `backend: k8s`; `endpoint` matches the same RFC-1123-label
regex as fork-sandbox.sh's own `--endpoint` flag, and `grant` is only
ever the literal string `required`. `check` additionally refuses a
`backend: k8s` seat whose resolved harness is not `claude`/`pi`, whose
resolved network is `sealed` (a pod's isolation is the NetworkPolicy's
job, not a sealed harness's), or that resolves any preset (a k8s seat
runs a composed pipeline through `pipelines` instead).

`pipelines` is fleet.yaml-only and LLM-only: a mapping from size key
(^[a-z][a-z0-9-]{0,15}$) to an inline `--pipeline` spec, with `default`
required. Every spec must hold at least one `c` and one `r` segment (a
composed seat never runs code unreviewed); whether it compiles is checked
bash-side with the spec compiler itself. A seat with `pipelines` may not
set `preset`, `harness` or `model` in fleet.yaml: the spec names every
step's harness and model. fleet.yaml `thinking` is allowed beside it and
means the reasoning effort of every code and plan segment (an --effort
level; review and maintain segments keep their own high default); each
row's code and plan seats must take it, checked bash-side. The persona
frontmatter's values for `preset`, `harness`, `model` and `thinking` are
ignored for such a seat (by `check` here and by fleet.sh's `resolve`),
not refused: shared personas carry defaults a fleet entry cannot unset,
and the `pipelines:` table is the more specific source. Every other frontmatter field resolves as usual. Both
backends accept it. `review-brief` and `finalize` are fleet.yaml-only,
valid only alongside `pipelines`, and name files directly under the
personas directory (the persona override's bare-name rule; existence is
checked bash-side). The postmaster passes them as `--review-brief` and
`--finalize-script`.

`protocol` (fleet.yaml or frontmatter, fleet.yaml winning) names a shared
block of protocol text, <prompts-dir>/protocol-<name>.md, that the
postmaster prints into the seat's wake handoff right after the persona
body. A bare name only, never a path, the same shape rule as `persona`.
Existence of the file is checked bash-side (fork-sandbox-fleet.sh's
`check`), against the prompts directory; this only validates the shape.

`services` is fleet.yaml-only and takes a YAML boolean. It controls
whether a postmaster wake, local or k8s, launches the project's per-run
services.

`wake-when` is fleet.yaml-only as well: a suffix (^[a-z0-9][a-z0-9._-]*$)
naming the postmaster's per-seat wake gate, $HOOKS_DIR/wake-when.<suffix>
(see docs/agent-mail.md: exit 0 wakes, 1 defers, 3 skips, anything else
fails open). Unlike `grant` it is legal on a handler seat: the gate guards a
spawn, whatever the seat is.

`on-silence` is fleet.yaml-only and LLM-only. `flag` has the postmaster
flag the thread when a wake of the seat exits 0 having posted nothing
(unless the seat already replied on the run's review target);
`retry` does the same and also re-wakes the seat once when every reply
file it wrote was discarded as malformed, or when it wrote none and has no
reply yet on its review target (see docs/agent-mail.md). Leave
it unset on a seat whose protocol allows a silent wake.

`on-failure` is fleet.yaml-only: `flag` (the default, the same as leaving
it unset) or `note`. A `note` seat is advisory: a failure the postmaster
attributes to it (a crashed or silent wake, a discarded reply, retry
exhaustion) is recorded as a per-thread seat note and a `note` event
instead of flagging the thread needs-operator. Unlike `on-silence` it is
legal on a handler seat: a handler can fail on a thread just as an LLM
seat can.

`retry-backoff` is fleet.yaml-only: the seat's own crash-retry schedule,
replacing $FORK_SANDBOX_POSTMASTER_RETRY_BACKOFF for that seat alone. Same
grammar (one or more non-negative integers of seconds, comma-joined, e.g.
"300,600,1200,1200"); its length is the seat's retry cap. Unset means the
postmaster-wide schedule. Legal on a handler seat.

`review-target` is fleet.yaml-only too, same reason as `backend`: a seat
must not know it is the one moving a review thread's shared target.
Value is the literal string `sets` or `follow` (see docs/agent-mail.md
for what each means to the postmaster). `check` refuses more than one
`sets` seat per fleet. Either backend may carry it.

This script owns every validation rule for both documents -- YAML
validity, the schema, name shape, the harness/network enums (including
refusing `pi-local`, which fork-sandbox-preset-parse.py accepts but this
registry does not: the two-axis spelling `harness: pi` + `network: sealed`
is the only one here), the requirement that `network: sealed` only ever
resolves against harness `pi` (checked both within one document and, in
`check`, against the fleet.yaml/frontmatter-merged result, since either
document can be individually valid and still combine into an illegal
pair), the agent/list namespace, list membership, and persona-file
existence -- and reports every error it finds, not just the first,
addressed by path (`agents.reviewer.modle`).

`check` accumulates every error across the whole fleet file and every
persona it declares, prints them all to stderr, and exits 1. On success
it exits 0 and emits two lines to stdout per non-handler agent, every
preset line first, then every protocol line:

    agent\t<name>\tpreset\t<value>         (empty value when the agent has
                                             no preset, fleet.yaml or
                                             persona frontmatter)
    agent\t<name>\tprotocol\t<value>       (likewise for protocol)

plus, only for a seat that sets them (fleet.yaml-only):

    agent\t<name>\tpipelines\t<key=spec ...>
    agent\t<name>\treview-brief\t<value>
    agent\t<name>\tfinalize\t<value>

This spares fork-sandbox-fleet.sh a second pass over every persona file
just to learn each agent's resolved preset for the preset-file-exists
and protocol-file-exists checks below: `check` already parses every
persona's frontmatter once, to validate it, so it hands back what it
found along the way. A reader keys on the field column, never position. Handler
agents are omitted (a handler is host config, not a preset-bearing LLM
seat -- see `handler: exec` above). `dump` and `frontmatter` are for the
bash side's `resolve`/`expand`/`roster` verbs: same validation, but since
each is asked about one document at a time, printing every accumulated
error before exiting 1 is just as correct and keeps one validation
routine instead of two.

`dump` emits tab-separated facts about the fleet file:

    agent\t<name>\tpersona\t<value>        (24 lines per agent, always,
    agent\t<name>\tharness\t<value>         empty value when unset -- the
    agent\t<name>\tmodel\t<value>           bash side treats unset and
    agent\t<name>\tnetwork\t<value>         empty identically via ${x:-y})
    agent\t<name>\tthinking\t<value>
    agent\t<name>\tdescription\t<value>
    agent\t<name>\twake-on-cc\t<value>
    agent\t<name>\trefresh-at\t<value>
    agent\t<name>\ttriage\t<value>
    agent\t<name>\tpreset\t<value>
    agent\t<name>\thandler\t<value>
    agent\t<name>\tcommand\t<value>
    agent\t<name>\tbackend\t<value>
    agent\t<name>\tendpoint\t<value>
    agent\t<name>\tgrant\t<value>
    agent\t<name>\treview-target\t<value>
    agent\t<name>\twake-when\t<value>
    agent\t<name>\tservices\t<value>
    agent\t<name>\ton-silence\t<value>
    agent\t<name>\tprotocol\t<value>
    agent\t<name>\ton-failure\t<value>
    agent\t<name>\tretry-backoff\t<value>
    agent\t<name>\tpipelines\t<value>      (`key=spec` pairs, space-joined,
    agent\t<name>\treview-brief\t<value>    file order)
    agent\t<name>\tfinalize\t<value>
    list\t<name>                           (once per list, so an empty
    list_member\t<name>\t<member>           list still appears; members
                                             in file order)
    triage\t<field>\t<value>               (harness/model, two lines,
                                             only when a top-level
                                             `triage:` block is present;
                                             zero lines when the fleet
                                             file has no such block)
    budget_reserve\tspawns\t<n>            (two lines, only when a
    budget_reserve\tagents\t<a,b,...>       `budget-reserve:` block is
                                             present; agents in file
                                             order, comma-joined)

`frontmatter` emits, for one persona file:

    field\tharness\t<value>
    field\tmodel\t<value>
    field\tnetwork\t<value>
    field\tthinking\t<value>
    field\tdescription\t<value>
    field\twake-on-cc\t<value>
    field\trefresh-at\t<value>
    field\ttriage\t<value>
    field\tpreset\t<value>
    field\tprotocol\t<value>

always ten lines, empty value when unset. A persona file with no leading
`---` frontmatter block is valid and reported as all-empty, not an error.

Requires PyYAML, like fork-sandbox-preset-parse.py; a machine without it
gets a plain error naming the package, not a traceback.
"""

import os
import re
import sys

try:
    import yaml
except ImportError:
    sys.stderr.write(
        "Error: the fleet file is YAML, and parsing it needs the PyYAML\n"
        "python module, which this machine does not have. Install it\n"
        "(commonly packaged as python-yaml or python3-yaml).\n"
    )
    sys.exit(1)

HARNESSES = ("claude", "pi", "codex")
NAME_RE = re.compile(r"^[a-z0-9][a-z0-9-]*$")
# Preset names follow the discoverer-id shape (underscores allowed),
# distinct from NAME_RE (agent/list names, no underscore) -- mirrors
# fork-sandbox.sh's own --preset name-shape check.
PRESET_NAME_RE = re.compile(r"^[a-z0-9][a-z0-9_-]*$")
BACKENDS = ("local", "k8s")
# Copied byte-for-byte from fork-sandbox.sh's own --endpoint flag parse
# (its "--endpoint takes a name matching" error) -- one shape in two
# places is a bug, so if that regex ever changes, this one must change
# with it.
ENDPOINT_RE = re.compile(r"^[a-z0-9]([a-z0-9-]*[a-z0-9])?$")
WAKE_WHEN_RE = re.compile(r"^[a-z0-9][a-z0-9._-]*$")
FIELDS = ("persona", "harness", "model", "network", "thinking",
          "description", "wake-on-cc", "refresh-at", "triage", "preset",
          "handler", "command", "backend", "endpoint", "grant",
          "review-target", "wake-when", "services", "on-silence",
          "protocol", "on-failure", "pipelines", "review-brief", "finalize",
          "retry-backoff")
# handler/command are deliberately absent here -- see the module
# docstring's "handler: exec" paragraph: a handler seat is host config,
# fleet.yaml-only, and refused as an unknown key in persona frontmatter.
FRONTMATTER_FIELDS = ("harness", "model", "network", "thinking",
                       "description", "wake-on-cc", "refresh-at", "triage",
                       "preset", "protocol")
# LLM-seat-only fields: refused alongside `handler: exec` (decision: a
# handler is a script seat, not an LLM seat to tune). wake-on-cc is
# deliberately absent: it governs routing (does this seat wake on a Cc at
# all), which applies to a handler exactly as it does an LLM seat.
LLM_ONLY_FIELDS = ("harness", "model", "network", "thinking", "triage",
                    "persona", "refresh-at", "preset", "backend",
                    "endpoint", "grant", "review-target", "services",
                    "on-silence", "protocol", "pipelines", "review-brief",
                    "finalize")
# A `pipelines:` seat runs whatever its chosen spec names, so these may not
# sit beside it in fleet.yaml, and a persona frontmatter's values for them
# (and for `thinking`) are ignored: the spec already names every step's
# harness and model, and a preset is a second pipeline. fleet.yaml
# `thinking` IS allowed beside `pipelines`: it is the --effort of every
# code and plan segment of the row a wake runs (fork-sandbox-fleet.sh's
# check holds each row's code and plan seats to a harness that takes it).
# A persona's `thinking` stays ignored, so a shared persona's default
# never silently sets it.
PIPELINES_EXCLUSIVE = ("preset", "harness", "model")
# Size keys of a `pipelines:` table: the token a wake-when gate writes.
PIPELINE_KEY_RE = re.compile(r"^[a-z][a-z0-9-]{0,15}$")
# What fork-sandbox-pipeline-spec.py's segments can spell, joined by `-`.
# Compiling the spec is fork-sandbox-fleet.sh's job (never a second
# parser); this only keeps the resolve encoding (`key=spec ...`) safe.
PIPELINE_SPEC_RE = re.compile(r"^[a-z0-9]+(-[a-z0-9]+)*$")
# Only these two are wired up on the postmaster side (pm_triage_wake's
# pi and claude arms); a triage seat naming any other harness would
# validate here and then silently run as claude at launch, so the
# enum for this one field is narrower than the general HARNESSES tuple.
TRIAGE_HARNESSES = ("claude", "pi")
TRIAGE_SEAT_FIELDS = ("harness", "model")
# No default for `model`: unlike a real agent seat, the classifier's
# model default is harness-gated on the bash side (pm_triage_wake),
# because a flat default here would hand a claude-only alias to a pi
# seat's local endpoint. See fork-sandbox-postmaster.sh's pm_spawn_wake
# for the identical reasoning on a per-agent seat's own model default.
# "model": "" is not a real default (nothing runs with an empty --model
# flag) -- it just gives dump()'s `triage[field]` lookup a key to find
# for every TRIAGE_SEAT_FIELDS entry, the same way an unset per-agent
# field resolves to an empty line rather than a missing one.
TRIAGE_SEAT_DEFAULTS = {"harness": "claude", "model": ""}
BUDGET_RESERVE_KEYS = ("spawns", "agents")

# Names no agent or list may take, mapped to why. Both are reserved
# everywhere (`check` and `dump` share this, so a broken fleet file
# defining either is caught the same way regardless of which verb reads
# it first): "all" because fork-sandbox-fleet.sh's `expand` treats @all
# as the built-in every-agent address, not a lookup; "operator" because
# every documented `mail send`/`mail reply` sends operator mail as the
# literal address @operator, and an agent or list resolving that name
# would let it stand in for the real operator -- breaking rule 1's
# operator reset and the kit's "mail from @operator outranks everything"
# framing.
BUILTIN_RESERVED = {
    "all": "the built-in @all list",
    "operator": "the human operator's mail address",
}


def reserved_names():
    return dict(BUILTIN_RESERVED)


def check_reserved(name, path, reserved, errors):
    if name in reserved:
        errors.append(f"{path}: '{name}' is reserved ({reserved[name]}); "
                       f"choose a different name")

# Mirrors fork-sandbox.sh line 2795's --refresh-at grammar exactly -- one
# grammar in two places is a bug, so if that regex ever changes, this one
# must change with it.
REFRESH_AT_RE = re.compile(r"^[0-9]+(\.[0-9]+)?$")


class DupKeyError(ValueError):
    """Raised in place of exiting, so callers can accumulate this alongside
    every other error instead of losing the rest of the document."""


class DupKeyLoader(yaml.SafeLoader):
    """SafeLoader that refuses duplicate mapping keys instead of silently
    keeping the last one -- a duplicated agent would otherwise merge into
    one definition with no sign anything was lost. Duplicated verbatim
    from fork-sandbox-preset-parse.py rather than shared, per that file's
    own convention of keeping each parser self-contained."""


def _no_dup_mapping(loader, node, deep=False):
    seen = set()
    for key_node, _ in node.value:
        key = loader.construct_object(key_node, deep=deep)
        if key in seen:
            raise DupKeyError(
                f"duplicate key '{key}' (line {key_node.start_mark.line + 1})"
            )
        seen.add(key)
    return yaml.SafeLoader.construct_mapping(loader, node, deep)


DupKeyLoader.add_constructor(
    yaml.resolver.BaseResolver.DEFAULT_MAPPING_TAG, _no_dup_mapping
)


def scalar(value, path, errors):
    """A string-ish scalar, with the characters that would corrupt the
    tab-separated output refused here rather than mangled downstream.
    Appends to `errors` and returns None on failure, rather than exiting,
    so a caller can keep validating the rest of the document."""
    if isinstance(value, bool) or not isinstance(value, (str, int, float)):
        errors.append(f"{path}: expected a string, got {type(value).__name__}")
        return None
    value = str(value)
    if not value:
        errors.append(f"{path}: empty value")
        return None
    if "\t" in value or "\n" in value:
        errors.append(f"{path}: value may not contain tabs or newlines")
        return None
    return value


def check_harness(value, path, errors):
    if value == "pi-local":
        errors.append(
            f"{path}: 'pi-local' is not a harness here; use 'harness: pi' "
            f"together with 'network: sealed'"
        )
        return ""
    if value not in HARNESSES:
        errors.append(
            f"{path}: takes 'claude', 'pi' or 'codex', not '{value}'"
        )
        return ""
    return value


def check_network(value, path, errors):
    if value not in ("pinned", "sealed"):
        errors.append(f"{path}: takes 'pinned' or 'sealed', not '{value}'")
        return ""
    return value


def check_network_harness_pair(harness, network, path, errors):
    """'sealed' is a property of the harness (only 'pi' has a self-hosted
    endpoint to seal), not of either file format, so this runs both on a
    single document's own fields and, from cmd_check, on the two fields
    after fleet.yaml/frontmatter precedence is applied -- an agent can be
    individually valid in both documents and still resolve to an illegal
    pair. An empty harness is left alone: unspecified defers to whatever
    consumes the registry, per the header's no-defaulting rule."""
    if network == "sealed" and harness not in ("", "pi"):
        errors.append(f"{path}: network 'sealed' requires harness 'pi'; "
                       f"'{harness}' has no self-hosted-endpoint path")


# Must match FS_EFFORT_LEVELS in fork-sandbox-lib.sh.
EFFORT_LEVELS = ("low", "medium", "high", "xhigh", "max")


def check_thinking_effort(harness, thinking, preset, path, errors):
    """A claude seat's `thinking` becomes `claude --effort <thinking>` at
    wake, so it must be a level the CLI takes. `harness` is the resolved
    value, with empty already defaulted to claude as postmaster.sh does.
    A claude seat with a preset may not set thinking at all: the preset's
    agents carry their own claude-args. (A `pipelines:` seat's thinking is
    checked separately, by the caller.)"""
    if harness != "claude" or not thinking:
        return
    if thinking not in EFFORT_LEVELS:
        errors.append(f"{path}.thinking: on a claude seat this is the "
                      f"--effort level, one of {', '.join(EFFORT_LEVELS)}; "
                      f"not '{thinking}'")
    elif preset:
        errors.append(f"{path}.thinking: a claude seat with a preset cannot "
                      f"set thinking; give the preset's agent a claude-args "
                      f"key instead")


def check_triage_seat(value, label, errors):
    """Validates the top-level `triage:` block -- the wake classifier's own
    sandbox seat, distinct from the per-agent `triage: false` opt-out
    checked by check_triage_field. Presence of the key (even `triage: {}`
    or `triage:` with no value) turns triage on fleet-wide, defaulted from
    TRIAGE_SEAT_DEFAULTS; absence of the key entirely means triage stays
    off, which the caller checks before ever calling this.

    No `network` key: pm_triage_wake's pi arm always launches through
    agent-sandboxed, which is unconditionally sealed and refuses any
    egress flag, and its claude arm can never be sealed (a sealed claude
    session cannot reach the Anthropic API). Either harness's network is
    therefore a fixed fact about that harness, not something a fleet
    file can configure -- so there is nothing here for `network` to mean."""
    path = f"{label}: triage"
    if value is None:
        value = {}
    if not isinstance(value, dict):
        errors.append(f"{path}: must be a mapping of harness/model")
        value = {}
    seat = dict(TRIAGE_SEAT_DEFAULTS)
    for key, v in value.items():
        field_path = f"{path}.{key}"
        if key == "harness":
            sv = scalar(v, field_path, errors)
            if sv is not None:
                if sv in TRIAGE_HARNESSES:
                    seat["harness"] = sv
                else:
                    errors.append(
                        f"{field_path}: takes 'claude' or 'pi' -- the only "
                        f"harnesses the triage classifier launches, not "
                        f"'{sv}'"
                    )
        elif key == "model":
            sv = scalar(v, field_path, errors)
            if sv is not None:
                seat["model"] = sv
        else:
            errors.append(f"{field_path}: unknown key")
    return seat


def check_budget_reserve(value, label, errors):
    """Shape of the top-level `budget-reserve:` block: both keys required,
    `spawns` a YAML integer >= 1, `agents` a non-empty list of names.
    Whether each name is a declared agent needs the agents and lists, so
    that half is check_budget_reserve_agents, run once they are parsed.
    Returns {"spawns": int, "agents": [name, ...]}."""
    path = f"{label}: budget-reserve"
    out = {"spawns": 0, "agents": []}
    if not isinstance(value, dict):
        errors.append(f"{path}: must be a mapping of spawns/agents")
        return out
    for key, v in value.items():
        field_path = f"{path}.{key}"
        if key == "spawns":
            if isinstance(v, bool) or not isinstance(v, int) or v < 1:
                errors.append(f"{field_path}: must be a positive integer")
            else:
                out["spawns"] = v
        elif key == "agents":
            if not isinstance(v, list) or not v:
                errors.append(f"{field_path}: must be a non-empty list of "
                               f"agent names")
                continue
            for i, name in enumerate(v):
                nv = scalar(name, f"{field_path}[{i}]", errors)
                if nv is not None and nv not in out["agents"]:
                    out["agents"].append(nv)
        else:
            errors.append(f"{field_path}: unknown key")
    for key in BUDGET_RESERVE_KEYS:
        if key not in value:
            errors.append(f"{path}.{key}: required")
    return out


def check_budget_reserve_agents(reserve, agents, lists, reserved, label,
                                errors):
    for name in reserve["agents"]:
        path = f"{label}: budget-reserve.agents"
        if name in reserved:
            errors.append(f"{path}: '{name}' is reserved ({reserved[name]}), "
                           f"not an agent")
        elif name in lists:
            errors.append(f"{path}: '{name}' names a list; only agents can "
                           f"hold a reserve")
        elif name not in agents:
            errors.append(f"{path}: '{name}' is not a defined agent")


def check_wake_on_cc(value, path, errors):
    """Unlike every other seat field, this one must be a YAML boolean, not
    a string -- so it is checked directly against the raw YAML value
    rather than going through scalar() first, which explicitly rejects
    bool."""
    if not isinstance(value, bool):
        errors.append(f"{path}: must be a YAML boolean")
        return ""
    return "true" if value else "false"


def check_triage_field(value, path, errors):
    """The per-agent triage opt-out, `triage: false`: a YAML boolean, not a
    string, same shape as check_wake_on_cc and kept separate rather than
    shared, matching this file's small-single-purpose-checkers
    convention."""
    if not isinstance(value, bool):
        errors.append(f"{path}: must be a YAML boolean")
        return ""
    return "true" if value else "false"


def check_refresh_at(value, path, errors):
    if not REFRESH_AT_RE.fullmatch(value):
        errors.append(f"{path}: must be a fraction like 0.5 or an "
                       f"absolute token count, not '{value}'")
        return ""
    return value


def check_persona(value, path, errors):
    """A persona: override names a file directly under personas-dir
    (<personas-dir>/<name>.md, per the header contract), never a path --
    an absolute value or one with a '/' would resolve differently on the
    bash side (plain string concatenation) than here (os.path.join,
    which silently discards personas_dir for an absolute value)."""
    if value != os.path.basename(value) or value in (".", ".."):
        errors.append(f"{path}: must be a bare filename within the "
                       f"personas directory, not a path, got '{value}'")
        return ""
    return value


def check_pipelines(value, path, errors):
    """A `pipelines:` table: size token -> inline --pipeline spec. Returns
    the resolve encoding, `key=spec` pairs space-joined in file order
    (neither half can hold a space or '='), or "" on any error. Whether
    each spec compiles is checked bash-side, with the spec compiler
    itself."""
    if not isinstance(value, dict) or not value:
        errors.append(f"{path}: must be a non-empty mapping of size key "
                       f"to --pipeline spec")
        return ""
    pairs = []
    ok = True
    for key, spec in value.items():
        key = str(key)
        kpath = f"{path}.{key}"
        if not PIPELINE_KEY_RE.fullmatch(key):
            errors.append(f"{kpath}: size keys match "
                           f"^[a-z][a-z0-9-]{{0,15}}$")
            ok = False
            continue
        if not isinstance(spec, str) or not PIPELINE_SPEC_RE.fullmatch(spec):
            errors.append(f"{kpath}: must be an inline --pipeline spec "
                           f"like copus1-ropus1, not '{spec}'")
            ok = False
            continue
        segments = spec.split("-")
        if not any(seg.startswith("c") for seg in segments) or \
                not any(seg.startswith("r") for seg in segments):
            errors.append(f"{kpath}: '{spec}' needs at least one c (code) "
                           f"and one r (review) segment -- a composed seat "
                           f"never runs code unreviewed")
            ok = False
            continue
        pairs.append(f"{key}={spec}")
    if "default" not in {str(k) for k in value}:
        errors.append(f"{path}.default: required -- the row a wake runs "
                       f"when no size is chosen")
        ok = False
    return " ".join(pairs) if ok else ""


def check_seat_file(value, path, errors):
    """review-brief:/finalize: name a file directly under the personas
    directory, the persona override's shape rule. Existence is checked
    bash-side (fork-sandbox-fleet.sh's `check`)."""
    return check_persona(value, path, errors)


def check_protocol(value, path, errors):
    """A protocol: names <prompts-dir>/protocol-<value>.md, so it gets
    check_persona's shape rule: a bare name, never a path. Existence of
    the file is checked bash-side (fork-sandbox-fleet.sh's `check`),
    against the prompts directory the postmaster reads."""
    if value != os.path.basename(value) or value in (".", ".."):
        errors.append(f"{path}: must be a bare protocol name, not a "
                       f"path, got '{value}'")
        return ""
    return value


def check_preset(value, path, errors):
    """A preset: names a bare preset name, resolved bash-side against the
    presets directory -- never a path or a '.yaml' suffix. Existence of
    the named file is checked bash-side (fork-sandbox-fleet.sh's `check`);
    this only validates the name's shape, mirroring fork-sandbox.sh's own
    --preset name-shape check."""
    if not PRESET_NAME_RE.fullmatch(value):
        errors.append(f"{path}: preset names match ^[a-z0-9][a-z0-9_-]*$, "
                       f"not '{value}'")
        return ""
    return value


def check_handler(value, path, errors):
    """The only accepted value is the literal string 'exec' -- a handler
    seat is a deterministic script, not an LLM seat with a choice of
    harnesses, so there is nothing else for this field to mean."""
    if value != "exec":
        errors.append(f"{path}: takes 'exec', not '{value}'")
        return ""
    return value


def check_command(value, path, errors):
    """Mirrors check_persona: a bare name only, never a path -- resolution
    happens entirely host-side (fork-sandbox-postmaster.sh), against the
    operator's own handlers directory, never PATH or a repo/clone, so
    anything that could escape a single path component is refused here
    at the earliest possible point."""
    if value != os.path.basename(value) or value in (".", ".."):
        errors.append(f"{path}: must be a bare command name, not a "
                       f"path, got '{value}'")
        return ""
    return value


def check_backend(value, path, errors):
    """The backend a seat spawns on: 'local' (the default, never written
    here by this parser -- see the header's no-defaulting rule) or 'k8s'."""
    if value not in BACKENDS:
        errors.append(f"{path}: takes 'local' or 'k8s', not '{value}'")
        return ""
    return value


def check_endpoint(value, path, errors):
    """A K8S_PROXY_ENDPOINTS entry name; only meaningful with
    'backend: k8s', enforced by check_backend_fields_pair."""
    if not ENDPOINT_RE.fullmatch(value):
        errors.append(f"{path}: takes a name matching "
                       f"^[a-z0-9]([a-z0-9-]*[a-z0-9])?$, not '{value}'")
        return ""
    return value


def check_grant(value, path, errors):
    """The only accepted value is the literal string 'required'; only
    meaningful with 'backend: k8s', enforced by check_backend_fields_pair."""
    if value != "required":
        errors.append(f"{path}: takes 'required', not '{value}'")
        return ""
    return value


def check_review_target(value, path, errors):
    """The only accepted values are the literal strings 'sets' and
    'follow'. Cross-seat rules (at most one 'sets' seat per fleet, either
    value only alongside 'backend: k8s') are business logic over the
    whole document, not a single field's shape, so they live in
    cmd_check, not here."""
    if value not in ("sets", "follow"):
        errors.append(f"{path}: takes 'sets' or 'follow', not '{value}'")
        return ""
    return value


def check_wake_when(value, path, errors):
    """A hook-name suffix: the postmaster runs $HOOKS_DIR/wake-when.<value>
    before spawning this seat. Shape only -- whether the hook exists is the
    postmaster's call at spawn time, and a missing one fails open."""
    if not WAKE_WHEN_RE.fullmatch(value):
        errors.append(f"{path}: wake-when suffixes match "
                       f"^[a-z0-9][a-z0-9._-]*$, not '{value}'")
        return ""
    return value


def check_on_silence(value, path, errors):
    """Accepted values are 'flag' and 'retry'. Absent means a wake that
    posts nothing is a valid outcome, which is the default."""
    if value not in ("flag", "retry"):
        errors.append(f"{path}: takes 'flag' or 'retry', not '{value}'")
        return ""
    return value


def check_on_failure(value, path, errors):
    """Accepted values are 'flag' (the default) and 'note'."""
    if value not in ("flag", "note"):
        errors.append(f"{path}: takes 'flag' or 'note', not '{value}'")
        return ""
    return value


RETRY_BACKOFF_RE = re.compile(r"^[0-9]+(,[0-9]+)*$")


def check_retry_backoff(value, path, errors):
    """The grammar $FORK_SANDBOX_POSTMASTER_RETRY_BACKOFF takes
    (pm_parse_retry_backoff), minus the empty list."""
    if not RETRY_BACKOFF_RE.match(value):
        errors.append(f"{path}: expected comma-separated non-negative "
                      f"integers (seconds), not '{value}'")
        return ""
    return value


def check_backend_fields_pair(backend, endpoint, grant, path, errors):
    """endpoint/grant only mean anything to the k8s spawn path; on any
    other backend they would silently do nothing, so refuse the
    combination here, on the raw per-document value, the same way
    check_network_harness_pair does for harness/network."""
    if endpoint and backend != "k8s":
        errors.append(f"{path}.endpoint: only valid with 'backend: k8s'")
    if grant and backend != "k8s":
        errors.append(f"{path}.grant: only valid with 'backend: k8s'")


def load_and_validate(fleet_file, label, errors):
    """Returns (agents, lists, triage, budget_reserve), best-effort --
    callers only trust them when `errors` is still empty afterward.
    `budget_reserve` is None when the fleet file has no top-level
    `budget-reserve:` key, else the checked {"spawns", "agents"} dict. `triage` is None when the
    fleet file has no top-level `triage:` key at all (triage off
    fleet-wide); otherwise a fully-defaulted {"harness", "model"} dict
    (see check_triage_seat for why there is no `network` key), even for
    `triage: {}` -- presence of the key, not its contents, is what turns
    triage on."""
    reserved = reserved_names()
    try:
        with open(fleet_file, encoding="utf-8") as f:
            doc = yaml.load(f, Loader=DupKeyLoader)
    except OSError as e:
        errors.append(f"{label}: unreadable: {e}")
        return {}, {}, None, None
    except (yaml.YAMLError, DupKeyError) as e:
        errors.append(f"{label}: not valid YAML: {e}")
        return {}, {}, None, None

    if doc is None:
        doc = {}
    if not isinstance(doc, dict):
        errors.append(f"{label}: the document must be a mapping with "
                       f"'agents' and/or 'lists'")
        return {}, {}, None, None
    for key in doc:
        if key not in ("agents", "lists", "triage", "budget-reserve"):
            errors.append(f"{label}: unknown top-level key '{key}'; a "
                           f"fleet file has 'agents', 'lists', 'triage' "
                           f"and 'budget-reserve'")

    triage = check_triage_seat(doc.get("triage"), label, errors) \
        if "triage" in doc else None
    budget_reserve = check_budget_reserve(doc["budget-reserve"], label, errors) \
        if "budget-reserve" in doc else None

    agents_doc = doc.get("agents") or {}
    lists_doc = doc.get("lists") or {}
    if not isinstance(agents_doc, dict):
        errors.append(f"{label}: 'agents' must be a mapping of agent name "
                       f"to definition")
        agents_doc = {}
    if not isinstance(lists_doc, dict):
        errors.append(f"{label}: 'lists' must be a mapping of list name "
                       f"to definition")
        lists_doc = {}

    agents = {}
    for name, props in agents_doc.items():
        name = str(name)
        if not NAME_RE.fullmatch(name):
            errors.append(f"{label}: agents.{name}: agent names match "
                           f"^[a-z0-9][a-z0-9-]*$")
            continue
        if name in reserved:
            check_reserved(name, f"{label}: agents.{name}", reserved, errors)
            continue
        if not isinstance(props, dict):
            errors.append(f"{label}: agents.{name}: expected a mapping of "
                           f"properties")
            continue
        agent = dict.fromkeys(FIELDS, "")
        for prop, value in (props or {}).items():
            path = f"agents.{name}.{prop}"
            if prop == "persona":
                v = scalar(value, path, errors)
                if v is not None:
                    agent["persona"] = check_persona(v, path, errors)
            elif prop in ("model", "thinking", "description"):
                v = scalar(value, path, errors)
                if v is not None:
                    agent[prop] = v
            elif prop == "harness":
                v = scalar(value, path, errors)
                if v is not None:
                    agent["harness"] = check_harness(v, path, errors)
            elif prop == "network":
                v = scalar(value, path, errors)
                if v is not None:
                    agent["network"] = check_network(v, path, errors)
            elif prop == "services":
                agent["services"] = check_wake_on_cc(value, path, errors)
            elif prop == "wake-on-cc":
                agent["wake-on-cc"] = check_wake_on_cc(value, path, errors)
            elif prop == "triage":
                agent["triage"] = check_triage_field(value, path, errors)
            elif prop == "refresh-at":
                v = scalar(value, path, errors)
                if v is not None:
                    agent["refresh-at"] = check_refresh_at(v, path, errors)
            elif prop == "preset":
                v = scalar(value, path, errors)
                if v is not None:
                    agent["preset"] = check_preset(v, path, errors)
            elif prop == "handler":
                v = scalar(value, path, errors)
                if v is not None:
                    agent["handler"] = check_handler(v, path, errors)
            elif prop == "command":
                v = scalar(value, path, errors)
                if v is not None:
                    agent["command"] = check_command(v, path, errors)
            elif prop == "backend":
                v = scalar(value, path, errors)
                if v is not None:
                    agent["backend"] = check_backend(v, path, errors)
            elif prop == "endpoint":
                v = scalar(value, path, errors)
                if v is not None:
                    agent["endpoint"] = check_endpoint(v, path, errors)
            elif prop == "grant":
                v = scalar(value, path, errors)
                if v is not None:
                    agent["grant"] = check_grant(v, path, errors)
            elif prop == "review-target":
                v = scalar(value, path, errors)
                if v is not None:
                    agent["review-target"] = check_review_target(v, path, errors)
            elif prop == "wake-when":
                v = scalar(value, path, errors)
                if v is not None:
                    agent["wake-when"] = check_wake_when(v, path, errors)
            elif prop == "on-silence":
                v = scalar(value, path, errors)
                if v is not None:
                    agent["on-silence"] = check_on_silence(v, path, errors)
            elif prop == "on-failure":
                v = scalar(value, path, errors)
                if v is not None:
                    agent["on-failure"] = check_on_failure(v, path, errors)
            elif prop == "retry-backoff":
                v = scalar(value, path, errors)
                if v is not None:
                    agent["retry-backoff"] = check_retry_backoff(v, path, errors)
            elif prop == "protocol":
                v = scalar(value, path, errors)
                if v is not None:
                    agent["protocol"] = check_protocol(v, path, errors)
            elif prop == "pipelines":
                agent["pipelines"] = check_pipelines(value, path, errors)
            elif prop in ("review-brief", "finalize"):
                v = scalar(value, path, errors)
                if v is not None:
                    agent[prop] = check_seat_file(v, path, errors)
            else:
                errors.append(f"{label}: {path}: unknown key")
        check_network_harness_pair(agent["harness"], agent["network"],
                                    f"{label}: agents.{name}", errors)
        check_backend_fields_pair(agent["backend"], agent["endpoint"],
                                   agent["grant"], f"{label}: agents.{name}",
                                   errors)
        if not agent["pipelines"] and "pipelines" not in (props or {}):
            for field in ("review-brief", "finalize"):
                if field in (props or {}):
                    errors.append(f"{label}: agents.{name}.{field}: only "
                                   f"valid alongside 'pipelines'")
        if agent["handler"]:
            if not agent["command"]:
                errors.append(f"{label}: agents.{name}.command: required "
                               f"when 'handler' is set")
            for field in LLM_ONLY_FIELDS:
                if agent[field]:
                    errors.append(
                        f"{label}: agents.{name}.{field}: not allowed "
                        f"alongside 'handler: exec' -- a handler seat is "
                        f"a script, not an LLM seat to tune")
        elif agent["command"]:
            errors.append(f"{label}: agents.{name}.handler: 'command' "
                           f"requires 'handler: exec'")
        agents[name] = agent

    lists = {}
    for name, props in lists_doc.items():
        name = str(name)
        if not NAME_RE.fullmatch(name):
            errors.append(f"{label}: lists.{name}: list names match "
                           f"^[a-z0-9][a-z0-9-]*$")
            continue
        if name in reserved:
            check_reserved(name, f"{label}: lists.{name}", reserved, errors)
            continue
        if not isinstance(props, dict):
            errors.append(f"{label}: lists.{name}: expected a mapping "
                           f"with 'members'")
            continue
        members = []
        saw_members = False
        for prop, value in (props or {}).items():
            if prop != "members":
                errors.append(f"{label}: lists.{name}.{prop}: unknown key")
                continue
            saw_members = True
            if not isinstance(value, list) or not value:
                errors.append(f"{label}: lists.{name}.members: must be a "
                               f"non-empty list of agent names")
                continue
            for i, m in enumerate(value):
                mv = scalar(m, f"lists.{name}.members[{i}]", errors)
                if mv is not None:
                    members.append(mv)
        if not saw_members:
            errors.append(f"{label}: lists.{name}: needs 'members'")
        lists[name] = members

    for name in agents:
        if name in lists:
            errors.append(f"{label}: '{name}' is defined as both an "
                           f"agent and a list")

    for name, members in lists.items():
        for m in members:
            if m in lists:
                errors.append(f"{label}: lists.{name}.members: '{m}' "
                               f"names a list; lists cannot contain lists")
            elif m not in agents:
                errors.append(f"{label}: lists.{name}.members: '{m}' is "
                               f"not a defined agent")

    if budget_reserve is not None:
        check_budget_reserve_agents(budget_reserve, agents, lists, reserved,
                                    label, errors)

    return agents, lists, triage, budget_reserve


def parse_frontmatter(path, label, errors):
    """Returns a dict of the FRONTMATTER_FIELDS (empty string when
    unset). A file with no leading '---' block is valid: all fields
    empty, nothing appended to errors."""
    try:
        with open(path, encoding="utf-8") as f:
            text = f.read()
    except OSError as e:
        errors.append(f"persona '{label}': unreadable: {e}")
        return dict.fromkeys(FRONTMATTER_FIELDS, "")

    fm = dict.fromkeys(FRONTMATTER_FIELDS, "")
    lines = text.split("\n")
    if not lines or lines[0].rstrip("\r") != "---":
        return fm

    end = None
    for i in range(1, len(lines)):
        if lines[i].rstrip("\r") == "---":
            end = i
            break
    if end is None:
        errors.append(f"persona '{label}': frontmatter opens with '---' "
                       f"but never closes")
        return fm

    block = "\n".join(lines[1:end])
    try:
        doc = yaml.load(block, Loader=DupKeyLoader) if block.strip() else {}
    except (yaml.YAMLError, DupKeyError) as e:
        errors.append(f"persona '{label}': frontmatter is not valid "
                       f"YAML: {e}")
        return fm
    if doc is None:
        doc = {}
    if not isinstance(doc, dict):
        errors.append(f"persona '{label}': frontmatter must be a mapping")
        return fm

    for key, value in doc.items():
        path_ = f"persona '{label}' frontmatter.{key}"
        if key in ("model", "thinking", "description"):
            v = scalar(value, path_, errors)
            if v is not None:
                fm[key] = v
        elif key == "harness":
            v = scalar(value, path_, errors)
            if v is not None:
                fm["harness"] = check_harness(v, path_, errors)
        elif key == "network":
            v = scalar(value, path_, errors)
            if v is not None:
                fm["network"] = check_network(v, path_, errors)
        elif key == "wake-on-cc":
            fm["wake-on-cc"] = check_wake_on_cc(value, path_, errors)
        elif key == "triage":
            fm["triage"] = check_triage_field(value, path_, errors)
        elif key == "refresh-at":
            v = scalar(value, path_, errors)
            if v is not None:
                fm["refresh-at"] = check_refresh_at(v, path_, errors)
        elif key == "preset":
            v = scalar(value, path_, errors)
            if v is not None:
                fm["preset"] = check_preset(v, path_, errors)
        elif key == "protocol":
            v = scalar(value, path_, errors)
            if v is not None:
                fm["protocol"] = check_protocol(v, path_, errors)
        else:
            errors.append(f"{path_}: unknown key")
    check_network_harness_pair(fm["harness"], fm["network"],
                                f"persona '{label}' frontmatter", errors)
    return fm


def cmd_check(fleet_file, label, personas_dir):
    errors = []
    reserved = reserved_names()
    agents, lists, _triage, _reserve = load_and_validate(fleet_file, label, errors)
    # Every non-handler agent's persona frontmatter is parsed below anyway
    # (to validate it) -- record each one's resolved `preset` (fleet.yaml's
    # own value if it set one, else the frontmatter's) along the way so the
    # caller (fleet.sh's cmd_check) can read it back off this same
    # single-process pass instead of re-invoking this parser once per
    # agent just to learn `preset`.
    resolved_presets = {}
    resolved_protocols = {}
    resolved_seat_keys = {}
    if not errors:
        setters = [name for name, agent in agents.items()
                   if agent["review-target"] == "sets"]
        if len(setters) > 1:
            errors.append(
                f"{label}: agents.{'/'.join(sorted(setters))}: only one "
                f"seat may carry 'review-target: sets' per fleet")
        for name, agent in agents.items():
            # A handler seat is a script, not an LLM seat -- the wake
            # contract never injects a persona body into it (stdin is
            # just the rendered thread), so it needs no persona file at
            # all; requiring one here would fail `check` for the wrong
            # reason. But `agent["persona"]` is itself one of the
            # LLM_ONLY_FIELDS refused in fleet.yaml for a handler seat,
            # so a leftover file only ever sits at the bare <name>.md
            # path -- and if it's there (e.g. an LLM seat converted to
            # a handler in place), resolve_with_dump still reads it and
            # falls back to its fields, so it still needs the same
            # frontmatter validation, including the LLM_ONLY_FIELDS
            # refusal, that a non-handler seat's persona gets.
            if agent["handler"] == "exec":
                persona_path = os.path.join(personas_dir, f"{name}.md")
                if os.path.isfile(persona_path):
                    fm = parse_frontmatter(persona_path, persona_path,
                                            errors)
                    for field in LLM_ONLY_FIELDS:
                        if field == "persona":
                            continue
                        if fm.get(field):
                            errors.append(
                                f"agents.{name}: persona file "
                                f"'{persona_path}' sets '{field}', not "
                                f"allowed alongside 'handler: exec' -- a "
                                f"handler seat is a script, not an LLM "
                                f"seat to tune")
                continue
            persona_name = agent["persona"] or f"{name}.md"
            persona_path = os.path.join(personas_dir, persona_name)
            if not os.path.isfile(persona_path):
                errors.append(f"agents.{name}: persona file "
                               f"'{persona_path}' does not exist")
                continue
            fm = parse_frontmatter(persona_path, persona_path, errors)
            if agent["pipelines"]:
                # A composed seat: the fleet entry's `pipelines:` table is
                # the more specific source and says "the spec decides", so
                # the persona's own harness/model/thinking/preset (shared
                # personas carry defaults a fleet entry cannot unset) are
                # ignored, not refused. fleet.yaml setting harness/model/
                # preset beside `pipelines:` is still refused below.
                fm = dict(fm)
                for field in PIPELINES_EXCLUSIVE + ("thinking",):
                    fm[field] = ""
            check_network_harness_pair(
                agent["harness"] or fm["harness"],
                agent["network"] or fm["network"],
                f"agents.{name}", errors)
            resolved_presets[name] = agent["preset"] or fm.get("preset", "")
            resolved_protocols[name] = (agent["protocol"]
                                        or fm.get("protocol", ""))
            if agent["pipelines"]:
                # fleet.yaml only: the frontmatter's values were dropped
                # above. Setting harness/model/preset here beside
                # `pipelines:` is the operator contradicting themselves.
                # `thinking` is the one exception (PIPELINES_THINKING).
                for field in PIPELINES_EXCLUSIVE:
                    if agent[field]:
                        errors.append(
                            f"agents.{name}.{field}: not allowed alongside "
                            f"'pipelines' -- the spec names every seat's "
                            f"harness and model")
                if agent["thinking"] and agent["thinking"] not in EFFORT_LEVELS:
                    errors.append(
                        f"agents.{name}.thinking: beside 'pipelines' this "
                        f"is the --effort level of every code and plan "
                        f"segment, one of {', '.join(EFFORT_LEVELS)}; not "
                        f"'{agent['thinking']}'")
            else:
                check_thinking_effort(
                    agent["harness"] or fm["harness"] or "claude",
                    agent["thinking"] or fm["thinking"],
                    resolved_presets[name], f"agents.{name}", errors)
            resolved_seat_keys[name] = (agent["pipelines"],
                                        agent["review-brief"],
                                        agent["finalize"])
            if agent["backend"] == "k8s":
                # Every harness (claude, pi, codex) has a k8s path; whether
                # a CLUSTER postmaster holds the credential a claude or
                # codex seat needs is `check --cluster`'s question.
                resolved_network = agent["network"] or fm["network"]
                if resolved_network == "sealed":
                    errors.append(
                        f"agents.{name}: backend 'k8s' seat: a pod's "
                        f"isolation is the NetworkPolicy's job; set "
                        f"'network: pinned' for this seat")
                if resolved_presets[name]:
                    errors.append(
                        f"agents.{name}: a preset seat cannot run on "
                        f"backend k8s; a k8s seat runs a composed "
                        f"pipeline through the 'pipelines' key instead")
        # The bash side (fleet_is_agent) treats a bare <name>.md under
        # personas-dir as making `name` an agent even with no fleet.yaml
        # entry at all -- so a list sharing that name is the same
        # agent/list collision the check above catches within fleet.yaml,
        # just with one half of it living on disk instead.
        for name in lists:
            persona_path = os.path.join(personas_dir, f"{name}.md")
            if os.path.isfile(persona_path):
                errors.append(f"lists.{name}: '{name}' is defined as a "
                               f"list, but persona file '{persona_path}' "
                               f"also makes it a valid agent name")
        # Symmetrically, that same bare-<name>.md rule makes a persona
        # file with no fleet.yaml entry at all a real agent too -- one
        # `check` must validate, or it stays silent on exactly the
        # frontmatter errors `resolve`/`expand` then hit later.
        try:
            persona_files = sorted(os.listdir(personas_dir))
        except OSError as e:
            errors.append(f"{label}: personas dir '{personas_dir}': "
                           f"unreadable: {e}")
            persona_files = []
        for fname in persona_files:
            if not fname.endswith(".md"):
                continue
            name = fname[:-len(".md")]
            if name in agents or name in lists or not NAME_RE.fullmatch(name):
                continue
            persona_path = os.path.join(personas_dir, fname)
            if name in reserved:
                check_reserved(name, persona_path, reserved, errors)
                continue
            fm = parse_frontmatter(persona_path, persona_path, errors)
            resolved_presets[name] = fm.get("preset", "")
            resolved_protocols[name] = fm.get("protocol", "")
    if errors:
        for e in errors:
            sys.stderr.write(f"Error: {e}\n")
        sys.exit(1)
    sys.stdout.write("".join(f"agent\t{name}\tpreset\t{value}\n"
                              for name, value in resolved_presets.items()))
    sys.stdout.write("".join(f"agent\t{name}\tprotocol\t{value}\n"
                              for name, value in resolved_protocols.items()))
    for field, i in (("pipelines", 0), ("review-brief", 1), ("finalize", 2)):
        sys.stdout.write("".join(
            f"agent\t{name}\t{field}\t{keys[i]}\n"
            for name, keys in resolved_seat_keys.items() if keys[i]))
    sys.exit(0)


def cmd_dump(fleet_file, label):
    errors = []
    agents, lists, triage, reserve = load_and_validate(fleet_file, label, errors)
    if errors:
        for e in errors:
            sys.stderr.write(f"Error: {e}\n")
        sys.exit(1)
    out = []
    for name, agent in agents.items():
        for field in FIELDS:
            out.append(f"agent\t{name}\t{field}\t{agent[field]}")
    for name, members in lists.items():
        out.append(f"list\t{name}")
        for m in members:
            out.append(f"list_member\t{name}\t{m}")
    if triage is not None:
        for field in TRIAGE_SEAT_FIELDS:
            out.append(f"triage\t{field}\t{triage[field]}")
    if reserve is not None:
        out.append(f"budget_reserve\tspawns\t{reserve['spawns']}")
        out.append(f"budget_reserve\tagents\t{','.join(reserve['agents'])}")
    sys.stdout.write("".join(line + "\n" for line in out))
    sys.exit(0)


def cmd_frontmatter(persona_file, label):
    errors = []
    fm = parse_frontmatter(persona_file, label, errors)
    if errors:
        for e in errors:
            sys.stderr.write(f"Error: {e}\n")
        sys.exit(1)
    out = [f"field\t{field}\t{fm[field]}" for field in FRONTMATTER_FIELDS]
    sys.stdout.write("".join(line + "\n" for line in out))
    sys.exit(0)


def usage_exit():
    sys.stderr.write(
        "Usage: fork-sandbox-fleet-parse.py check <fleet-file> <label> "
        "<personas-dir>\n"
        "       fork-sandbox-fleet-parse.py dump <fleet-file> <label>\n"
        "       fork-sandbox-fleet-parse.py frontmatter <persona-file> "
        "<label>\n"
    )
    sys.exit(1)


def main():
    mode = sys.argv[1] if len(sys.argv) > 1 else ""
    if mode == "check" and len(sys.argv) == 5:
        cmd_check(sys.argv[2], sys.argv[3], sys.argv[4])
    elif mode == "dump" and len(sys.argv) == 4:
        cmd_dump(sys.argv[2], sys.argv[3])
    elif mode == "frontmatter" and len(sys.argv) == 4:
        cmd_frontmatter(sys.argv[2], sys.argv[3])
    else:
        usage_exit()


if __name__ == "__main__":
    main()
