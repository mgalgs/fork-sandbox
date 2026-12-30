#!/usr/bin/env bash
# fork-sandbox-fleet.sh — Registry of who the fleet's agents are: what
# harness/model/network/thinking seat each runs on, and which lists name
# groups of them
#
# Usage: fork-sandbox-fleet.sh check [--cluster]
#        fork-sandbox-fleet.sh resolve <name>
#        fork-sandbox-fleet.sh resolve-triage
#        fork-sandbox-fleet.sh resolve-budget-reserve
#        fork-sandbox-fleet.sh expand <addr>[,<addr>...]
#        fork-sandbox-fleet.sh roster
#        fork-sandbox-fleet.sh members
#        fork-sandbox-fleet.sh teardown <agent> [--thread <id>]
#        fork-sandbox-fleet.sh teardown --all
#
# Two sources of truth, machine config over content:
#
#   - Persona files, <personas-dir>/<name>.md: a markdown body (the
#     agent's standing instructions, opaque to this script) with an
#     optional YAML frontmatter block carrying `description`, `harness`,
#     `model`, `network` (pinned|sealed), `thinking`, `wake-on-cc`,
#     `refresh-at`, `triage`, `preset` and `protocol`.
#     $FORK_SANDBOX_PERSONAS_DIR, default ~/.config/fork-sandbox/personas.
#   - The fleet file, a YAML mapping of `agents` (name -> optional
#     persona/harness/model/network/thinking/wake-on-cc/refresh-at/triage/
#     preset/protocol overrides, OR handler/command for a script seat -- see
#     "Handler seats" below; plus backend/endpoint/grant, fleet.yaml-only
#     keys with their own rules -- see fork-sandbox-fleet-parse.py's
#     module docstring, not restated here), `lists` (name -> members, a
#     list of agent names), and an optional top-level `triage` block
#     (harness/model for the wake classifier's own sandbox seat -- see
#     `resolve-triage` below) and an optional top-level `budget-reserve`
#     block (spawns/agents: the last `spawns` of a thread's spawn budget
#     are held for those seats -- see `resolve-budget-reserve` below).
#     $FORK_SANDBOX_FLEET_FILE, default ~/.config/fork-sandbox/fleet.yaml.
#
# Precedence per seat field is fleet.yaml agent entry, then persona
# frontmatter, then empty -- applied here in bash, not by the parser.
# Resolution reports what is configured and applies no defaults; a
# defaulting policy belongs to whatever consults this registry, not to
# it. An agent may resolve with every field empty; that is valid output,
# not an error.
#
# Handler seats (`handler: exec` + `command: <name>` in a fleet.yaml
# agent entry -- see fork-sandbox-fleet-parse.py's module docstring for
# the full schema) are a second, disjoint kind of agent: a deterministic
# script the postmaster runs instead of spawning an LLM sandbox.
# `handler`/`command` are fleet.yaml-only (never read from persona
# frontmatter, and a handler seat needs no persona file at all), carry
# no defaulting fallback, and are mutually exclusive with every
# harness/model/network/thinking/triage/preset override -- `check`
# refuses the combination. `command` is a bare name resolved ONLY against
# $FORK_SANDBOX_HANDLERS_DIR (default ~/.config/fork-sandbox/handlers)
# -- never PATH, a repo, or a clone -- and `check` requires
# `$FORK_SANDBOX_HANDLERS_DIR/<command>` to exist and be executable;
# fork-sandbox-postmaster.sh re-checks the same thing at wake time. See
# that script's header for the wake contract a handler runs under.
#
# A `preset:` override (fleet.yaml or persona frontmatter, same
# precedence as every other LLM-seat field) names a
# $PRESETS_DIR/<name>.yaml (default ~/.config/fork-sandbox/presets,
# overridable via $FORK_SANDBOX_PRESETS_DIR or $FORK_SANDBOX_CONFIG_DIR --
# the same chain fork-sandbox.sh's own --preset flag resolves against) that
# the postmaster passes as `--preset <name>` at spawn -- see
# fork-sandbox-postmaster.sh's THE WAKE section for what that changes about
# a seat's wake. `check` requires the named file to exist; it does not
# validate the preset's own contents (fork-sandbox.sh does that at spawn
# time). Refused, alongside every other LLM-seat field, on a handler seat.
#
# A `protocol: <name>` override (fleet.yaml or persona frontmatter, same
# precedence as every other LLM-seat field) names a shared block of
# protocol text -- reply format, verdict tags and the like -- that several
# personas can share instead of each carrying its own drifting copy. The
# file is <prompts-dir>/protocol-<name>.md, flat because the prompts dir
# ships to a cluster postmaster as a ConfigMap, which holds no
# subdirectories. <prompts-dir> is $FORK_SANDBOX_PROMPTS_DIR, else
# $FORK_SANDBOX_CONFIG_DIR/prompts, else ~/.config/fork-sandbox/prompts --
# the same directory the postmaster reads its fleet-kit.md overlay from.
# The value is a bare name, never a path (the same shape rule as
# `persona:`). The postmaster prints the file into the seat's wake handoff
# immediately after the persona body and before the blank line that
# follows it, VERBATIM: no frontmatter stripping (a protocol file that
# starts with `---` prints that line too), no trimming, no separator. So
# the handoff is kit, blank line, persona body, protocol bytes, blank
# line, the rest; persona body + protocol bytes is byte-for-byte what one
# undivided persona body holding both would have printed, and a seat with
# no protocol gets exactly the handoff it got before the field existed.
# `check` requires the file to exist. Refused, alongside every other
# LLM-seat field, on a handler seat.
#
# A `pipelines:` table (fleet.yaml only) makes the seat a composed seat:
# size key -> inline `--pipeline` spec, e.g.
#   pipelines: {default: copus1-ropus1, xs: csonnet1-ropus1}
# `default` is required, keys match ^[a-z][a-z0-9-]{0,15}$, and every spec
# must compile (`check` runs fork-sandbox-pipeline-spec.py on it) and hold
# at least one `c` and one `r` segment. The seat's wake-when gate picks the
# row per wake (see fork-sandbox-postmaster.sh's THE WAKE). A `pipelines`
# seat may not set `preset`, `harness` or `model` in fleet.yaml; its
# fleet.yaml `thinking` is the --effort of every code and plan segment.
# Its persona frontmatter's preset/harness/model/thinking are ignored
# (by `check` and `resolve` alike, so a wake never sees them), not refused.
# Every other frontmatter field resolves as usual. Both backends accept it. `review-brief: <file>` and
# `finalize: <file>` (fleet.yaml only, each a bare file name under the
# personas directory that `check` requires to exist) are valid only
# alongside it; the postmaster passes them as `--review-brief` and
# `--finalize-script`.
#
# This is a registry, not a router or a store: it has no idea what
# fork-sandbox-mail.sh's message store holds, and never touches it.
# `expand` turns a `@list` address into its member `@agent` addresses
# ONLY at the moment it is called -- a message already sitting in the
# mail store keeps whatever address it was sent `To:`, list or agent,
# unexpanded, exactly like a real mailing-list archive keeps
# "To: list@example.com" rather than rewriting it to every subscriber.
# Expanding at send time or at read time is a router's job (a later
# round), not this script's.
#
# Verbs:
#
#   check          Validate the fleet file, every persona file it
#                  declares (handler seats excepted -- they need none),
#                  every bare <name>.md in the personas directory that
#                  makes `name` an agent on its own (see fleet_is_agent
#                  below), and, for every handler seat, that its command
#                  exists and is executable under $FORK_SANDBOX_HANDLERS_DIR,
#                  and, for every seat naming a protocol, that
#                  <prompts-dir>/protocol-<name>.md exists.
#                  Exits 0 silently if clean; otherwise prints every
#                  error found (not just the first) and exits 1. Refuses
#                  an agent or list named "all" (reserved for @all, see
#                  `expand` below) or "operator" (reserved for the human
#                  operator's mail address, see docs/agent-mail.md) --
#                  either would let the reserved address resolve as a
#                  real seat.
#   check --cluster
#                  Everything `check` does, plus the refusals for a
#                  postmaster running inside a pod (`fork-sandbox-
#                  postmaster.sh deliver --cluster` runs this at startup),
#                  each error naming the agent (or the triage block) and
#                  the reason: an agent seat (not a handler seat) whose
#                  resolved `backend` is not `k8s` (a cluster postmaster
#                  cannot run local seats, they need bwrap); a top-level
#                  `triage:` block (the classifier runs in a local
#                  sandbox); an agent seat whose resolved harness is not
#                  `pi`, or whose resolved preset names any agent whose
#                  harness is not `pi`. `pi` is always accepted; `claude`
#                  is accepted only when FORK_SANDBOX_CLUSTER_CLAUDE=1 (set
#                  by `install --postmaster` once
#                  K8S_POSTMASTER_CLAUDE_CREDENTIALS_FILE, the pool or
#                  K8S_POSTMASTER_CLAUDE_SECRET names a
#                  credential); `codex` only when
#                  FORK_SANDBOX_CLUSTER_CODEX=1 (set by `install
#                  --postmaster` once K8S_POSTMASTER_CODEX_SECRET names
#                  the managed codex login's Secret). A harness is
#                  compared by its part before any `/` (a preset may
#                  write `codex/<model>`); presets are read with
#                  fork-sandbox-preset-parse.py, never a second parser.
#                  A claude seat or claude preset agent whose model is a
#                  full Claude id (claude-opus-*, claude-sonnet-*,
#                  claude-fable-*, not ending in [1m]) is refused too,
#                  naming the alias to use: on the cluster it would get a
#                  200k window, and submit refuses it. So is a claude
#                  preset agent whose claude-args set the model (--model
#                  VALUE or --model=VALUE), which submit refuses too.
#                  Handler seats stay legal. Without --cluster, `check`
#                  behaves exactly as it always has.
#   resolve <name> Print exactly twenty-three lines for one agent: harness,
#                  model, thinking, network, persona-path, description,
#                  wake-on-cc, refresh-at, triage, preset, handler,
#                  command, backend, endpoint, grant, review-target,
#                  wake-when, services, on-silence, protocol, pipelines,
#                  review-brief, finalize.
#                  A field with nothing configured anywhere prints as an
#                  empty line -- output is always twenty-three
#                  lines, never fewer. A new line is only ever appended
#                  last, so positional readers keep their line numbers. A handler
#                  seat's harness/model/thinking/network/triage/preset/
#                  refresh-at/protocol lines are always empty (refused together at
#                  `check` time); its handler/command lines are the only
#                  ones populated besides persona-path/description/
#                  wake-on-cc. The last seven (backend/endpoint/grant/
#                  review-target/wake-when/services/on-silence) are fleet.yaml-only (see fork-sandbox-fleet-parse.py's
#                  module docstring for their rules) and so carry no
#                  persona-frontmatter fallback -- printed straight from
#                  the fleet file, empty when unset. protocol, the
#                  twentieth, is the bare name (not a path), fleet.yaml
#                  over frontmatter like the first ten. pipelines (21st)
#                  is the seat's size table as `key=spec` pairs, space-
#                  joined in file order (`default=copus1-ropus1
#                  xs=csonnet1-ropus1`); review-brief and finalize (22nd,
#                  23rd) are full paths under the personas directory. All
#                  three are fleet.yaml-only, empty when unset. A seat
#                  with pipelines prints empty harness/model/preset
#                  lines, and thinking only from fleet.yaml: its
#                  frontmatter's values are ignored.
#   resolve-on-failure <name>
#                  Print one line for one agent: its fleet.yaml
#                  `on-failure` value, `flag` or `note`, `flag` when unset
#                  (fleet.yaml-only, no persona fallback). Refuses an
#                  unknown agent exactly as `resolve` does. A verb of its
#                  own rather than a `resolve` line: callers that only
#                  need this one value need not read `resolve`'s shape.
#   resolve-retry-backoff <name>
#                  Print one line for one agent: its fleet.yaml
#                  `retry-backoff` list (e.g. `300,600,1200`), or an empty
#                  line when unset (the postmaster-wide schedule applies).
#                  Same refusal and same reason for a verb of its own.
#   resolve-triage Print exactly two lines for the wake classifier's own
#                  sandbox seat: harness, model. Reads only the fleet
#                  file's top-level `triage` block (no persona fallback --
#                  this is not a per-agent seat); every line is empty when
#                  the fleet file has no `triage:` key at all (triage off
#                  fleet-wide, see fork-sandbox-postmaster.sh). No
#                  network field: the classifier's egress is fixed by
#                  harness (sealed for pi, pinned for claude), not
#                  configurable, so there is nothing to report.
#   resolve-budget-reserve
#                  Print exactly two lines for the postmaster's per-thread
#                  spawn-budget reserve: `spawns` (a positive integer) and
#                  `agents` (comma-joined agent names, file order). Both
#                  lines are empty when the fleet file has no
#                  `budget-reserve:` block (no reserve).
#   expand <addr>[,<addr>...]
#                  Expand a comma-separated list of @-addresses: a
#                  `@list` becomes its members' `@agent` addresses, a
#                  `@agent` passes through unchanged, and the reserved
#                  `@all` becomes every agent in the fleet (fleet.yaml
#                  agents plus bare <name>.md personas, the same set
#                  `roster` walks). The reserved `@operator` succeeds
#                  with zero output -- it is a real address for routing
#                  purposes with no wake candidates behind it, so a
#                  caller can tell that sink apart from a typo'd name,
#                  which still exits 1 (see docs/agent-mail.md, Routing
#                  rules). Output is deduped by first-seen position, one
#                  address per line.
#   roster         Human-readable summary: every agent with its resolved
#                  seat, every list with its members. A handler seat
#                  prints in a distinct `handler=exec command=<name>
#                  wake-on-cc=<v>` form rather than the harness/model/...
#                  seat line, since harness/model/thinking/network/triage/
#                  preset are always empty for it (refused at check time by
#                  LLM_ONLY_FIELDS) -- but wake-on-cc is shown explicitly
#                  because it is NOT one of those: a handler seat can set
#                  it, and it genuinely governs whether that handler wakes
#                  on a Cc.
#   members        Every name `resolve <name>` succeeds for, one per line,
#                  sorted: fleet.yaml agents and bare <name>.md personas,
#                  each kept only if resolve accepts it. One process and
#                  one parse, so a caller testing many names (the
#                  postmaster asking whether a sender is a fleet agent)
#                  builds a set once instead of running resolve per name.
#                  A name not printed is one resolve would refuse.
#   teardown <agent> [--thread <id>]
#   teardown --all
#                  Destroy persistent (thread, agent) seat state: the
#                  workspace clone, the session record, and the session
#                  state dir under the postmaster's mail root (see
#                  fork-sandbox-postmaster.sh's STATE table). <agent> alone
#                  tears down every thread that agent has a seat on;
#                  --thread narrows to one seat (validated the same way
#                  <agent> is -- a single path component, so it cannot walk
#                  the removal outside the state tree); --all tears down
#                  every seat found. Refuses (naming the run) any seat with
#                  a live, not-yet-harvested run rather than pull a
#                  workspace out from under a running sandbox; a --all or
#                  bare-<agent> sweep still tears down every OTHER named
#                  seat and reports the refusal alongside them. That check
#                  is bookkeeping (runs/*.env), which the postmaster writes
#                  only after a spawn returns, so it is backstopped by a
#                  non-blocking probe of the workspace's OWN flock (the same
#                  one fork-sandbox.sh takes for the run's lifetime) --
#                  authoritative for a workspace already mid-clone, when no
#                  runs/*.env exists yet to read. The whole verb also holds
#                  the postmaster's own lock for its duration, so it cannot
#                  run against a mid-flight routing pass. Removing nothing
#                  is success, not an error. This is the one verb in this
#                  script that reads postmaster state
#                  ($FORK_SANDBOX_MAIL_ROOT/.postmaster) -- a deliberate,
#                  narrow exception (it is a fleet-lifecycle operation a
#                  user looks for on the fleet verb); no other verb here
#                  knows the store or the router exist.
#
# A missing fleet file is not an error by itself: `expand`/`resolve` of a
# bare agent still work from persona files alone (a personas directory
# with no fleet file is a valid fleet of unlisted agents). `check` and
# `roster`, which report on the fleet file as a whole, require it to
# exist and fail otherwise. Symmetrically, a missing personas directory
# only matters to the verbs that need to read a persona file.

set -euo pipefail

FLEET_FILE="${FORK_SANDBOX_FLEET_FILE:-$HOME/.config/fork-sandbox/fleet.yaml}"
PERSONAS_DIR="${FORK_SANDBOX_PERSONAS_DIR:-$HOME/.config/fork-sandbox/personas}"
# Where a handler seat's `command:` bare name resolves -- operator config
# only, per fork-sandbox-postmaster.sh's wake-contract posture: never PATH,
# a repo, or a clone. Read again, independently, by the postmaster at wake
# time (this script's `check` is a config-time backstop, not the only gate).
HANDLERS_DIR="${FORK_SANDBOX_HANDLERS_DIR:-$HOME/.config/fork-sandbox/handlers}"
# Where a seat's `preset:` bare name resolves -- the SAME env-var chain
# fork-sandbox.sh's own --preset flag resolves against
# (FORK_SANDBOX_PRESETS_DIR, else FORK_SANDBOX_CONFIG_DIR/presets, else
# $HOME/.config/fork-sandbox/presets), reproduced here rather than
# invented afresh, so a fleet-configured preset and a manually-launched
# --preset <name> always agree on where to look. Existence-only check;
# preset content is fork-sandbox.sh's to load and validate at spawn time.
PRESETS_DIR="${FORK_SANDBOX_PRESETS_DIR:-${FORK_SANDBOX_CONFIG_DIR:-$HOME/.config/fork-sandbox}/presets}"
# Where a seat's `protocol:` bare name resolves, as protocol-<name>.md --
# the same chain the postmaster's pm_kit_path resolves its prompts
# directory with, so `check` looks exactly where a wake will read.
PROMPTS_DIR="${FORK_SANDBOX_PROMPTS_DIR:-${FORK_SANDBOX_CONFIG_DIR:-$HOME/.config/fork-sandbox}/prompts}"
FLEET_NAME_RE='^[a-z0-9][a-z0-9-]*$'
FLEET_ADDR_RE='^@[a-z0-9][a-z0-9-]*$'

# Mirrors fork-sandbox-fleet-parse.py's BUILTIN_RESERVED -- one reserved
# set in two languages, same as FLEET_NAME_RE/NAME_RE above. `check`
# catches either name declared in fleet.yaml via the parser. These two
# are what the bash side must itself refuse to treat as a real agent via
# the bare-<name>.md-persona route, which never reaches the parser at
# all (see fleet_is_agent, fleet_all_agent_names, resolve_with_dump).
FLEET_RESERVED_NAMES=(all operator)

fleet_is_reserved() {
    local name="$1" r
    for r in "${FLEET_RESERVED_NAMES[@]}"; do
        [[ "$name" == "$r" ]] && return 0
    done
    return 1
}

script_dir="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
PARSE="$script_dir/fork-sandbox-fleet-parse.py"

# A preset name with no file under PRESETS_DIR may still be a --pipeline
# spec: fork-sandbox.sh's --preset falls back to compiling it (see
# fork-sandbox-pipeline-spec.py), and a file always wins. Validation must
# accept what that launch accepts.
fleet_preset_is_spec() {
    python3 "$script_dir/fork-sandbox-pipeline-spec.py" "$1" >/dev/null 2>&1
}

# The preset parser's output for a preset name: its file, or else its
# compiled spec, piped so nothing lands on disk.
fleet_parse_preset() {
    local preset="$1" file="$PRESETS_DIR/$1.yaml"
    if [[ -f "$file" ]]; then
        python3 "$script_dir/fork-sandbox-preset-parse.py" "$file" "$preset" "$file"
    else
        python3 "$script_dir/fork-sandbox-pipeline-spec.py" "$preset" \
            | python3 "$script_dir/fork-sandbox-preset-parse.py" /dev/stdin \
                "$preset" "--pipeline $preset"
    fi
}

# Only the teardown verb needs this (fs_pm_state_paths, fs_pm_find_live_run
# below) -- sourced unconditionally anyway, since every other verb's cost
# from doing so is a no-op: no vars this script already uses are shadowed.
# shellcheck source-path=SCRIPTDIR
# shellcheck source=fork-sandbox-lib.sh
# shellcheck disable=SC1091  # plain shellcheck cannot follow it; use -x
source "$script_dir/fork-sandbox-lib.sh"

usage() {
    # The header block is the documentation: print it from line 2 down to
    # the first non-comment line.
    sed -n '2,/^[^#]/{ /^#/s/^# \?//p }' "$0"
}

fleet_validate_name() {
    if [[ ! "$1" =~ $FLEET_NAME_RE ]]; then
        echo "Error: '$1' is not a valid name; names are lowercase" >&2
        echo "alphanumeric and '-' only, no leading '-'." >&2
        return 1
    fi
    return 0
}

# --thread is used as a single path component under three state trees
# (PM_WORKSPACES/$tid/$agent and friends), the same way <agent> is. Unlike
# an agent name, a thread id is not this script's to shape -- it comes from
# whatever mail source the postmaster reads -- so this only rejects what
# would escape that one path component, not what it may contain otherwise.
fleet_validate_thread() {
    if [[ -z "$1" || "$1" == */* || "$1" == "." || "$1" == ".." ]]; then
        echo "Error: '$1' is not a valid thread id; it must be a single" >&2
        echo "path component -- no '/', and not '.' or '..'." >&2
        return 1
    fi
    return 0
}

# A composed seat's fleet.yaml `thinking` is the postmaster's --effort for
# every code and plan segment of the row a wake runs (the launcher applies
# it to those seats only, and refuses a seat on a harness with no effort).
# $1 agent, $2 row key, $3 an already-compiled spec: every code and plan
# step's agent must be a claude or agy seat. Prints one error per segment.
check_row_code_effort() {
    local name="$1" key="$2" spec="$3" rc=0 parsed k steps=0
    local kind f2 f3 f4
    local -A row_harness=() row_action=() row_agent=()
    parsed="$(python3 "$script_dir/fork-sandbox-pipeline-spec.py" "$spec" \
        | python3 "$script_dir/fork-sandbox-preset-parse.py" /dev/stdin \
            "$spec" "--pipeline $spec")" || return 1
    while IFS=$'\t' read -r kind f2 f3 f4; do
        case "$kind.$f3" in
            agent.harness) row_harness[$f2]="$f4" ;;
            pipeline.*) [[ "$f2" == steps ]] && steps="$f3" ;;
            step.action) row_action[$f2]="$f4" ;;
            step.agent) row_agent[$f2]="$f4" ;;
        esac
    done <<< "$parsed"
    for ((k = 1; k <= steps; k++)); do
        case "${row_action[$k]}" in code|plan) ;; *) continue ;; esac
        case "${row_harness[${row_agent[$k]}]}" in
            claude|agy) ;;
            *)
                echo "Error: agents.$name.pipelines.$key: '$spec' step $k (${row_action[$k]}, agent '${row_agent[$k]}') runs on ${row_harness[${row_agent[$k]}]}, which takes no effort; agents.$name.thinking sets the effort of every code and plan segment, so drop it or seat that segment on claude or agy." >&2
                rc=1
                ;;
        esac
    done
    return "$rc"
}

cmd_check() {
    local cluster=0
    [[ "${1-}" == --cluster ]] && cluster=1
    if [[ ! -f "$FLEET_FILE" ]]; then
        echo "Error: check: no fleet file at '$FLEET_FILE'." >&2
        return 1
    fi
    if [[ ! -d "$PERSONAS_DIR" ]]; then
        echo "Error: check: no personas dir at '$PERSONAS_DIR'." >&2
        return 1
    fi
    local check_out
    check_out="$(python3 "$PARSE" check "$FLEET_FILE" "$FLEET_FILE" "$PERSONAS_DIR")" || return 1

    # The parser has no concept of the handlers/presets directories
    # (bash-side, operator-configured paths) -- so a handler seat's
    # command existing and being executable, and a preset seat's preset
    # file existing, are checked here, once the schema itself (incl. the
    # bare-name shapes and the handler/preset mutual-exclusion refusal)
    # is known good. fleet_read_agent (dump-only, no subprocess), not
    # resolve_with_dump, for every agent: handler/command are
    # fleet.yaml-only (no persona fallback, see the header's "Handler
    # seats" paragraph) so the dump always has the final answer for
    # them. A non-handler agent's resolved `preset` -- fleet.yaml's own
    # value if it set one, else the persona frontmatter's -- comes back
    # on $check_out's stdout: the `check` subprocess above already parses
    # every such persona's frontmatter once, to validate it, so it emits
    # the preset it found along the way instead of us re-invoking the
    # frontmatter parser per agent here. Each agent's resolved `protocol`
    # comes back the same way; lines are keyed by their field column, so
    # their order never matters here.
    local -A check_preset=() check_protocol=() check_pipelines=()
    local -A check_seat_file=()
    local check_kind check_name check_field check_value
    while IFS=$'\t' read -r check_kind check_name check_field check_value; do
        [[ "$check_kind" == agent ]] || continue
        case "$check_field" in
            preset) check_preset["$check_name"]="$check_value" ;;
            protocol) check_protocol["$check_name"]="$check_value" ;;
            pipelines) check_pipelines["$check_name"]="$check_value" ;;
            review-brief|finalize)
                check_seat_file["$check_name.$check_field"]="$check_value" ;;
        esac
    done <<< "$check_out"

    local rc=0
    local dump; dump="$(fleet_dump)"
    local -a agent_names=()
    local n
    while IFS= read -r n; do
        [[ -n "$n" ]] && agent_names+=("$n")
    done < <(fleet_all_agent_names "$dump")

    local name preset handler_path preset_path protocol protocol_path
    for name in "${agent_names[@]}"; do
        fleet_read_agent "$dump" "$name"
        if [[ "$fleet_handler" == exec ]]; then
            handler_path="$HANDLERS_DIR/$fleet_command"
            if [[ ! -e "$handler_path" ]]; then
                echo "Error: agents.$name.command: handler '$handler_path' does not exist." >&2
                rc=1
            elif [[ ! -f "$handler_path" ]]; then
                echo "Error: agents.$name.command: handler '$handler_path' is not a regular file." >&2
                rc=1
            elif [[ ! -x "$handler_path" ]]; then
                echo "Error: agents.$name.command: handler '$handler_path' is not executable." >&2
                rc=1
            fi
            continue
        fi
        preset="${check_preset[$name]:-}"
        if [[ -n "$preset" ]]; then
            preset_path="$PRESETS_DIR/$preset.yaml"
            if [[ ! -f "$preset_path" ]] && ! fleet_preset_is_spec "$preset"; then
                echo "Error: agents.$name.preset: preset '$preset' does not exist at '$preset_path', and does not parse as a --pipeline spec either." >&2
                rc=1
            fi
        fi
        protocol="${check_protocol[$name]:-}"
        if [[ -n "$protocol" ]]; then
            protocol_path="$PROMPTS_DIR/protocol-$protocol.md"
            if [[ ! -f "$protocol_path" ]]; then
                echo "Error: agents.$name.protocol: protocol file '$protocol_path' does not exist." >&2
                rc=1
            fi
        fi
        # Every `pipelines` row must compile exactly as `--pipeline` would
        # compile it at the wake; the parser only checked its shape.
        local pair row_key row_spec compile_err
        for pair in ${check_pipelines[$name]:-}; do
            row_key="${pair%%=*}" row_spec="${pair#*=}"
            if ! compile_err="$(python3 "$script_dir/fork-sandbox-pipeline-spec.py" "$row_spec" 2>&1 >/dev/null)"; then
                echo "Error: agents.$name.pipelines.$row_key: '$row_spec' does not compile as a --pipeline spec: ${compile_err#Error: }" >&2
                rc=1
            elif [[ -n "$fleet_thinking" ]]; then
                check_row_code_effort "$name" "$row_key" "$row_spec" || rc=1
            fi
        done
        local seat_field seat_path
        for seat_field in review-brief finalize; do
            [[ -n "${check_seat_file[$name.$seat_field]:-}" ]] || continue
            seat_path="$PERSONAS_DIR/${check_seat_file[$name.$seat_field]}"
            if [[ ! -f "$seat_path" ]]; then
                echo "Error: agents.$name.$seat_field: file '$seat_path' does not exist." >&2
                rc=1
            fi
        done
    done
    if (( cluster )); then
        check_cluster "$dump" "${agent_names[@]}" || rc=1
    fi
    return "$rc"
}

# Whether a cluster postmaster can run a seat on harness $1 (the part
# before any `/`): pi always; claude and codex only once install
# --postmaster has given the container that harness's credential, which it
# says with FORK_SANDBOX_CLUSTER_CLAUDE=1 / FORK_SANDBOX_CLUSTER_CODEX=1.
cluster_harness_ok() {
    case "$1" in
        pi) return 0 ;;
        claude) [[ "${FORK_SANDBOX_CLUSTER_CLAUDE:-}" == 1 ]] ;;
        codex) [[ "${FORK_SANDBOX_CLUSTER_CODEX:-}" == 1 ]] ;;
        *) return 1 ;;
    esac
}

# Why cluster_harness_ok refused harness $1, as the tail of an error line.
cluster_harness_refusal() {
    case "$1" in
        claude) echo "claude seats need a claude credential installed -- set K8S_POSTMASTER_CLAUDE_CREDENTIALS_FILE, K8S_POSTMASTER_CLAUDE_CREDENTIAL_POOL or K8S_POSTMASTER_CLAUDE_SECRET and re-run install --postmaster (run by hand, this check needs FORK_SANDBOX_CLUSTER_CLAUDE=1, which install sets when it ships one)" ;;
        codex) echo "codex seats need a managed codex login installed -- set K8S_POSTMASTER_CODEX_SECRET and re-run install --postmaster (run by hand, this check needs FORK_SANDBOX_CLUSTER_CODEX=1, which install sets when it ships one)" ;;
        *) echo "a cluster postmaster runs only pi, claude or codex seats" ;;
    esac
}

# A cluster seat on harness $2 ("claude", or anything else to pass) with
# model $3 must not be a full Claude model id: the cluster refuses one at
# submit (see fs_claude_k8s_alias_for). $1 names it in the error.
cluster_claude_model_ok() {
    local alias
    [[ "$2" == claude ]] || return 0
    alias="$(fs_claude_k8s_alias_for "$3")" || return 0
    echo "Error: $1: $(fs_claude_k8s_refusal "harness claude" "$3" "$alias")" >&2
    return 1
}

# The extra refusals of `check --cluster` (see the header). $1 is the fleet
# dump, the rest are every agent name. Prints every error found, not just
# the first.
check_cluster() {
    local dump="$1"; shift
    local rc=0 name harness preset handler backend pipelines
    local -a seat
    if grep -q $'^triage\t' <<< "$dump"; then
        echo "Error: triage: the triage classifier runs in a local sandbox, which a cluster postmaster cannot run." >&2
        rc=1
    fi
    for name in "$@"; do
        # Not $(...): that strips the trailing empty lines of the twenty-three.
        # Indexed by position, so the appended protocol line is never read.
        mapfile -t seat < <(resolve_with_dump "$dump" "$name")
        harness="${seat[0]-}" preset="${seat[9]-}" handler="${seat[10]-}" backend="${seat[12]-}"
        pipelines="${seat[20]-}"
        [[ "$handler" == exec ]] && continue
        if [[ "$backend" != k8s ]]; then
            echo "Error: agents.$name: a cluster postmaster cannot run local seats (they need bwrap); set backend: k8s." >&2
            rc=1
        fi
        if [[ -n "$pipelines" ]]; then
            # The spec names every seat's harness; the seat's own harness
            # line is empty and never runs. Each row is checked like a
            # preset, under the key that names it.
            local pair
            for pair in $pipelines; do
                check_cluster_preset "$name" "pipelines.${pair%%=*}" "${pair#*=}" || rc=1
            done
            continue
        fi
        local eff_harness="${harness:-claude}"
        if ! cluster_harness_ok "${eff_harness%%/*}"; then
            echo "Error: agents.$name.harness: $(cluster_harness_refusal "${eff_harness%%/*}") (resolved harness '$eff_harness')." >&2
            rc=1
        fi
        cluster_claude_model_ok "agents.$name.model" "${eff_harness%%/*}" "${seat[1]-}" || rc=1
        [[ -n "$preset" ]] || continue
        check_cluster_preset "$name" preset "$preset" || rc=1
    done
    return "$rc"
}

# check_cluster's per-preset half: every agent preset $3 seats must run on a
# cluster postmaster. $2 is the key the error names (`preset` or
# `pipelines.<size>`).
check_cluster_preset() {
    local name="$1" key="$2" preset="$3" rc=0
    local preset_out preset_kind preset_agent preset_field preset_value
    [[ -f "$PRESETS_DIR/$preset.yaml" ]] || fleet_preset_is_spec "$preset" || return 0
    if ! preset_out="$(fleet_parse_preset "$preset")"; then
        echo "Error: agents.$name.$key: preset '$preset' could not be parsed, so a cluster postmaster cannot tell what harnesses it runs." >&2
        return 1
    fi
    local -A preset_harness=()
    while IFS=$'\t' read -r preset_kind preset_agent preset_field preset_value; do
        [[ "$preset_kind" == agent ]] || continue
        if [[ "$preset_field" == model ]]; then
            cluster_claude_model_ok "agents.$name.$key: preset '$preset' agent '$preset_agent'" \
                "${preset_harness[$preset_agent]-}" "$preset_value" || rc=1
            continue
        fi
        if [[ "$preset_field" == claude_args ]]; then
            # Word-split, as the launcher splits a seat's claude-args.
            local -a preset_cargs=()
            local preset_flag
            read -r -a preset_cargs <<< "$preset_value"
            if preset_flag="$(fs_claude_args_model_flag "${preset_cargs[@]}")"; then
                echo "Error: agents.$name.$key: preset '$preset' agent '$preset_agent': its claude-args set the model ('$preset_flag'), which would override the seat's model on the cluster, and submit refuses it; give the model in the agent's model: field instead." >&2
                rc=1
            fi
            continue
        fi
        [[ "$preset_field" == harness ]] || continue
        local preset_leg="${preset_value%%/*}"
        preset_harness[$preset_agent]="$preset_leg"
        if ! cluster_harness_ok "$preset_leg"; then
            echo "Error: agents.$name.$key: preset '$preset' agent '$preset_agent' uses harness '$preset_value'; $(cluster_harness_refusal "$preset_leg")." >&2
            rc=1
        fi
    done <<< "$preset_out"
    return "$rc"
}

# Runs `dump` against $FLEET_FILE if it exists, else prints nothing. Both
# `resolve` and `expand` need this same TSV once each.
fleet_dump() {
    [[ -f "$FLEET_FILE" ]] || return 0
    python3 "$PARSE" dump "$FLEET_FILE" "$FLEET_FILE"
}

# Populates fleet_<field> globals from a dump for one agent name. Sets
# agent_declared=1 if the name appears in the dump as an agent at all.
fleet_read_agent() {
    local dump="$1" name="$2" kind aname field value
    fleet_persona="" fleet_harness="" fleet_model=""
    fleet_network="" fleet_thinking="" fleet_description=""
    fleet_wake_on_cc="" fleet_refresh_at="" fleet_triage=""
    fleet_preset="" fleet_handler="" fleet_command=""
    fleet_backend="" fleet_endpoint="" fleet_grant=""
    fleet_review_target="" fleet_wake_when="" fleet_services=""
    fleet_on_silence="" fleet_protocol="" fleet_on_failure=""
    fleet_pipelines="" fleet_review_brief="" fleet_finalize=""
    fleet_retry_backoff=""
    agent_declared=0
    [[ -n "$dump" ]] || return 0
    while IFS=$'\t' read -r kind aname field value; do
        [[ "$kind" == agent && "$aname" == "$name" ]] || continue
        agent_declared=1
        case "$field" in
            persona) fleet_persona="$value" ;;
            harness) fleet_harness="$value" ;;
            model) fleet_model="$value" ;;
            network) fleet_network="$value" ;;
            thinking) fleet_thinking="$value" ;;
            description) fleet_description="$value" ;;
            wake-on-cc) fleet_wake_on_cc="$value" ;;
            refresh-at) fleet_refresh_at="$value" ;;
            triage) fleet_triage="$value" ;;
            preset) fleet_preset="$value" ;;
            handler) fleet_handler="$value" ;;
            command) fleet_command="$value" ;;
            backend) fleet_backend="$value" ;;
            endpoint) fleet_endpoint="$value" ;;
            grant) fleet_grant="$value" ;;
            review-target) fleet_review_target="$value" ;;
            wake-when) fleet_wake_when="$value" ;;
            services) fleet_services="$value" ;;
            on-silence) fleet_on_silence="$value" ;;
            protocol) fleet_protocol="$value" ;;
            on-failure) fleet_on_failure="$value" ;;
            retry-backoff) fleet_retry_backoff="$value" ;;
            pipelines) fleet_pipelines="$value" ;;
            review-brief) fleet_review_brief="$value" ;;
            finalize) fleet_finalize="$value" ;;
        esac
    done <<< "$dump"
}

# Populates fm_<field> globals from a persona file's frontmatter.
fleet_read_frontmatter() {
    local persona_path="$1" out field value
    fm_harness="" fm_model="" fm_network="" fm_thinking="" fm_description=""
    fm_wake_on_cc="" fm_refresh_at="" fm_triage="" fm_preset="" fm_protocol=""
    out="$(python3 "$PARSE" frontmatter "$persona_path" "$persona_path")"
    while IFS=$'\t' read -r _ field value; do
        case "$field" in
            harness) fm_harness="$value" ;;
            model) fm_model="$value" ;;
            network) fm_network="$value" ;;
            thinking) fm_thinking="$value" ;;
            description) fm_description="$value" ;;
            wake-on-cc) fm_wake_on_cc="$value" ;;
            refresh-at) fm_refresh_at="$value" ;;
            triage) fm_triage="$value" ;;
            preset) fm_preset="$value" ;;
            protocol) fm_protocol="$value" ;;
        esac
    done <<< "$out"
}

# Core of `resolve`, given an already-computed dump (a caller doing many
# resolutions, like `roster`, computes the dump once and passes it here
# instead of paying a full YAML parse per agent).
resolve_with_dump() {
    local dump="$1" name="$2"
    fleet_validate_name "$name" || return 1

    fleet_read_agent "$dump" "$name"

    # A reserved name can never be a real agent even via a bare
    # <name>.md persona file with no fleet.yaml entry: `check`/`dump`
    # already refuse a fleet.yaml declaration (agent_declared can only
    # be true here if the parser accepted it, which it never does for a
    # reserved name), but a bare persona file never reaches the parser
    # at all, so this is the one place left to refuse it.
    if (( ! agent_declared )) && fleet_is_reserved "$name"; then
        echo "Error: resolve: unknown agent '$name' (no fleet.yaml entry" >&2
        echo "and '$name' is a reserved name, not a persona file)." >&2
        return 1
    fi

    local persona_path="$PERSONAS_DIR/${fleet_persona:-$name.md}"
    local fm_harness="" fm_model="" fm_network="" fm_thinking="" fm_description=""
    local fm_wake_on_cc="" fm_refresh_at="" fm_triage="" fm_preset=""
    local fm_protocol=""
    if [[ -f "$persona_path" ]]; then
        fleet_read_frontmatter "$persona_path"
    elif (( ! agent_declared )); then
        echo "Error: resolve: unknown agent '$name' (no fleet.yaml entry" >&2
        echo "and no persona file '$persona_path')." >&2
        return 1
    fi
    # A composed seat ignores its persona's harness/model/thinking/preset:
    # the `pipelines:` table says the spec decides (see the header), and a
    # wake must never be handed a frontmatter default for any of them.
    if [[ -n "$fleet_pipelines" ]]; then
        fm_harness="" fm_model="" fm_thinking="" fm_preset=""
    fi

    printf '%s\n' "${fleet_harness:-$fm_harness}"
    printf '%s\n' "${fleet_model:-$fm_model}"
    printf '%s\n' "${fleet_thinking:-$fm_thinking}"
    printf '%s\n' "${fleet_network:-$fm_network}"
    printf '%s\n' "$persona_path"
    printf '%s\n' "${fleet_description:-$fm_description}"
    printf '%s\n' "${fleet_wake_on_cc:-$fm_wake_on_cc}"
    printf '%s\n' "${fleet_refresh_at:-$fm_refresh_at}"
    printf '%s\n' "${fleet_triage:-$fm_triage}"
    printf '%s\n' "${fleet_preset:-$fm_preset}"
    # handler/command are fleet.yaml-only -- no frontmatter fallback, see
    # the header's "Handler seats" paragraph.
    printf '%s\n' "$fleet_handler"
    printf '%s\n' "$fleet_command"
    # backend/endpoint/grant are likewise fleet.yaml-only -- no
    # frontmatter fallback, see fork-sandbox-fleet-parse.py's docstring.
    printf '%s\n' "$fleet_backend"
    printf '%s\n' "$fleet_endpoint"
    printf '%s\n' "$fleet_grant"
    # review-target is likewise fleet.yaml-only -- no frontmatter
    # fallback, see fork-sandbox-fleet-parse.py's docstring.
    printf '%s\n' "$fleet_review_target"
    # wake-when, services and on-silence are fleet.yaml-only. New resolve lines must
    # always be appended, never inserted, or positional readers break.
    printf '%s\n' "$fleet_wake_when"
    printf '%s\n' "$fleet_services"
    printf '%s\n' "$fleet_on_silence"
    # protocol takes fleet.yaml over frontmatter, like the first ten, but
    # came later, so it is appended here rather than placed beside them.
    printf '%s\n' "${fleet_protocol:-$fm_protocol}"
    # pipelines, review-brief and finalize are fleet.yaml-only. pipelines
    # is `key=spec` pairs space-joined in file order; the two files print
    # as full paths, the way the persona path does.
    printf '%s\n' "$fleet_pipelines"
    printf '%s\n' "${fleet_review_brief:+$PERSONAS_DIR/$fleet_review_brief}"
    printf '%s\n' "${fleet_finalize:+$PERSONAS_DIR/$fleet_finalize}"
}

cmd_resolve() {
    local name="${1:?Usage: fork-sandbox-fleet.sh resolve <name>}"
    local dump; dump="$(fleet_dump)"
    resolve_with_dump "$dump" "$name"
}

# The candidates are every name resolve could accept -- one declared as an
# agent in the dump, or one with a <name>.md persona (the only two ways
# resolve_with_dump succeeds) -- and each is then put through
# resolve_with_dump itself, in a subshell, so the set is resolve's answer
# by construction rather than a re-derivation of its rules.
cmd_members() {
    local dump; dump="$(fleet_dump)"
    local -A cand=()
    local n f
    while IFS= read -r n; do
        [[ -n "$n" ]] && cand["$n"]=1
    done < <(awk -F'\t' '$1=="agent"{print $2}' <<< "$dump")
    for f in "$PERSONAS_DIR"/*.md; do
        [[ -e "$f" ]] || continue
        n="$(basename "$f" .md)"
        [[ -n "$n" ]] && cand["$n"]=1
    done
    for n in "${!cand[@]}"; do
        if ( resolve_with_dump "$dump" "$n" ) >/dev/null 2>&1; then
            printf '%s\n' "$n"
        fi
    done | LC_ALL=C sort
}

# resolve_with_dump does the unknown-agent refusal and leaves the fleet_*
# globals of this agent behind (fleet_read_agent); only on-failure is kept.
cmd_resolve_on_failure() {
    local name="${1:?Usage: fork-sandbox-fleet.sh resolve-on-failure <name>}"
    local dump; dump="$(fleet_dump)"
    resolve_with_dump "$dump" "$name" >/dev/null || return 1
    printf '%s\n' "${fleet_on_failure:-flag}"
}

cmd_resolve_retry_backoff() {
    local name="${1:?Usage: fork-sandbox-fleet.sh resolve-retry-backoff <name>}"
    local dump; dump="$(fleet_dump)"
    resolve_with_dump "$dump" "$name" >/dev/null || return 1
    printf '%s\n' "$fleet_retry_backoff"
}

# Populates triage_<field> globals (harness/model) for the wake
# classifier's own sandbox seat from a dump's `triage\t<field>\t<value>`
# lines (two tab-separated fields, unlike an agent line's four) --
# empty when the fleet file has no top-level `triage:` block at all.
fleet_read_triage() {
    local dump="$1" kind field value
    triage_harness="" triage_model=""
    [[ -n "$dump" ]] || return 0
    while IFS=$'\t' read -r kind field value; do
        [[ "$kind" == triage ]] || continue
        case "$field" in
            harness) triage_harness="$value" ;;
            model) triage_model="$value" ;;
        esac
    done <<< "$dump"
}

# Populates reserve_spawns / reserve_agents from a dump's
# `budget_reserve\t<field>\t<value>` lines -- empty when there is no
# `budget-reserve:` block.
fleet_read_budget_reserve() {
    local dump="$1" kind field value
    reserve_spawns="" reserve_agents=""
    [[ -n "$dump" ]] || return 0
    while IFS=$'\t' read -r kind field value; do
        [[ "$kind" == budget_reserve ]] || continue
        case "$field" in
            spawns) reserve_spawns="$value" ;;
            agents) reserve_agents="$value" ;;
        esac
    done <<< "$dump"
}

cmd_resolve_budget_reserve() {
    local dump; dump="$(fleet_dump)"
    fleet_read_budget_reserve "$dump"
    printf '%s\n' "$reserve_spawns"
    printf '%s\n' "$reserve_agents"
}

cmd_resolve_triage() {
    local dump; dump="$(fleet_dump)"
    fleet_read_triage "$dump"
    printf '%s\n' "$triage_harness"
    printf '%s\n' "$triage_model"
}

fleet_is_list() {
    local dump="$1" name="$2"
    [[ -n "$dump" ]] && grep -qx "list"$'\t'"$name" <<< "$dump"
}

fleet_is_agent() {
    local dump="$1" name="$2"
    { [[ -n "$dump" ]] && grep -q "^agent"$'\t'"$name"$'\t' <<< "$dump"; } \
        || { ! fleet_is_reserved "$name" && [[ -f "$PERSONAS_DIR/$name.md" ]]; }
}

fleet_list_members() {
    local dump="$1" name="$2"
    grep "^list_member"$'\t'"$name"$'\t' <<< "$dump" | cut -f3
}

# Every known agent name: fleet.yaml agents plus bare <name>.md personas,
# deduped, first-seen order (fleet.yaml agents first). Shared by
# `roster`, which prints this set, and `expand`'s @all reserved address,
# which expands to it -- one collection loop, not two copies of it.
fleet_all_agent_names() {
    local dump="$1"

    local -a agent_names=()
    local n
    while IFS= read -r n; do
        [[ -n "$n" ]] && agent_names+=("$n")
    done < <(awk -F'\t' '$1=="agent"{print $2}' <<< "$dump" | awk '!seen[$0]++')

    # fleet_is_agent treats a bare <name>.md under personas-dir as making
    # `name` an agent with no fleet.yaml entry at all; both callers'
    # "every agent" promise needs those names too.
    local f loner already existing
    for f in "$PERSONAS_DIR"/*.md; do
        [[ -e "$f" ]] || continue
        loner="$(basename "$f" .md)"
        [[ "$loner" =~ $FLEET_NAME_RE ]] || continue
        fleet_is_reserved "$loner" && continue
        fleet_is_list "$dump" "$loner" && continue
        already=0
        for existing in "${agent_names[@]:-}"; do
            [[ "$existing" == "$loner" ]] && { already=1; break; }
        done
        (( already )) || agent_names+=("$loner")
    done
    printf '%s\n' "${agent_names[@]:-}"
}

cmd_expand() {
    local input="${1:?Usage: fork-sandbox-fleet.sh expand <addr>[,<addr>...]}"
    local dump; dump="$(fleet_dump)"

    local -a addrs result=()
    IFS=',' read -ra addrs <<< "$input"
    local addr name already existing m
    for addr in "${addrs[@]}"; do
        # mail_validate_addr_list (fork-sandbox-mail.sh) normalizes stored
        # To:/Cc: headers as ", "-joined; strip that surrounding
        # whitespace here so expand can consume its own canonical input.
        addr="${addr#"${addr%%[![:space:]]*}"}"
        addr="${addr%"${addr##*[![:space:]]}"}"
        if [[ ! "$addr" =~ $FLEET_ADDR_RE ]]; then
            echo "Error: expand: '$addr' is not a valid address; addresses" >&2
            echo "look like '@name', lowercase alphanumeric and '-' only." >&2
            return 1
        fi
        name="${addr#@}"
        if [[ "$name" == "all" ]]; then
            # @all is a reserved auto-list, not a dump lookup: every
            # agent in the fleet, expanded the same way a real list's
            # members are (in-place, into the same dedup-as-it-appends
            # loop, so `@all,@x` composes for free).
            while IFS= read -r m; do
                [[ -n "$m" ]] || continue
                already=0
                for existing in "${result[@]:-}"; do
                    [[ "$existing" == "@$m" ]] && { already=1; break; }
                done
                (( already )) || result+=("@$m")
            done < <(fleet_all_agent_names "$dump")
        elif [[ "$name" == "operator" ]]; then
            # @operator is a real address for routing purposes with ZERO
            # wake candidates behind it -- succeeding with no output,
            # never resolving to anything expandable, IS the safety
            # property (see docs/agent-mail.md, "Routing rules"). Do not
            # "fix" this into resolving to something: every patch message
            # on every thread would convert to paid wakes with no error
            # anywhere.
            :
        elif fleet_is_list "$dump" "$name"; then
            while IFS= read -r m; do
                [[ -n "$m" ]] || continue
                already=0
                for existing in "${result[@]:-}"; do
                    [[ "$existing" == "@$m" ]] && { already=1; break; }
                done
                (( already )) || result+=("@$m")
            done < <(fleet_list_members "$dump" "$name")
        elif fleet_is_agent "$dump" "$name"; then
            already=0
            for existing in "${result[@]:-}"; do
                [[ "$existing" == "$addr" ]] && { already=1; break; }
            done
            (( already )) || result+=("$addr")
        else
            echo "Error: expand: unknown address '$addr'." >&2
            return 1
        fi
    done
    # Print nothing when result is empty -- the @operator sink's
    # zero-candidate case -- rather than the single blank line
    # "${result[@]:-}" emits for an empty array. "succeeds with zero
    # output" is the contract item 47's kickoff tooling keys on, so a
    # caller doing `mapfile -t seats < <(fleet expand ...)` must get an
    # empty array, not a one-element array holding an empty name.
    if (( ${#result[@]} )); then
        printf '%s\n' "${result[@]}"
    fi
}

cmd_roster() {
    if [[ ! -f "$FLEET_FILE" ]]; then
        echo "Error: roster: no fleet file at '$FLEET_FILE'." >&2
        return 1
    fi
    if [[ ! -d "$PERSONAS_DIR" ]]; then
        echo "Error: roster: no personas dir at '$PERSONAS_DIR'." >&2
        return 1
    fi
    local dump; dump="$(fleet_dump)"

    local -a agent_names=()
    while IFS= read -r n; do
        [[ -n "$n" ]] && agent_names+=("$n")
    done < <(fleet_all_agent_names "$dump")

    echo "Agents:"
    local name harness model thinking network persona description wake_on_cc refresh_at triage preset handler command
    # Reads only resolve's first twelve lines; the rest are left unread.
    for name in "${agent_names[@]}"; do
        { read -r harness; read -r model; read -r thinking; read -r network; \
          read -r persona; read -r description; read -r wake_on_cc; read -r refresh_at; \
          read -r triage; read -r preset; read -r handler; read -r command; } \
            < <(resolve_with_dump "$dump" "$name")
        if [[ -n "$handler" ]]; then
            printf '  %-20s handler=%-4s command=%-20s wake-on-cc=%-5s%s\n' \
                "$name" "$handler" "$command" "${wake_on_cc:--}" "${description:+  # $description}"
        else
            printf '  %-20s harness=%-8s model=%-12s thinking=%-8s network=%-8s wake-on-cc=%-5s refresh-at=%-6s triage=%-5s preset=%-8s persona=%s%s\n' \
                "$name" "${harness:--}" "${model:--}" "${thinking:--}" \
                "${network:--}" "${wake_on_cc:--}" "${refresh_at:--}" "${triage:--}" "${preset:--}" "$persona" "${description:+  # $description}"
        fi
    done

    local -a list_names=()
    while IFS= read -r n; do
        [[ -n "$n" ]] && list_names+=("$n")
    done < <(awk -F'\t' '$1=="list"{print $2}' <<< "$dump" | awk '!seen[$0]++')

    echo "Lists:"
    local members
    for name in "${list_names[@]}"; do
        members="$(fleet_list_members "$dump" "$name" | paste -sd, -)"
        printf '  %-20s members=%s\n' "$name" "$members"
    done
}

# ---- teardown (decision: the one narrow exception where this registry
# reads postmaster state -- see the header comment above cmd_teardown's
# entry in the Verbs: list) ----

# The postmaster state paths teardown needs (MAIL_ROOT, STATE, LOCK_FILE,
# RUNS, HARVESTED, PM_SESSION_STATE, PM_SESSIONS, PM_WORKSPACES) come from
# fs_pm_state_paths (fork-sandbox-lib.sh), shared with the same assignments
# in fork-sandbox-postmaster.sh -- not sourcing that script itself, since
# that would also pull in its own usage()/dispatch (decision 6: keep the
# coupling to exactly this verb).

# Mirrors pm_lock_acquire/pm_lock_release (fork-sandbox-postmaster.sh): the
# same flock(2) on the same file, so teardown and a routing pass cannot run
# at the same time. Non-blocking -- an operator running this interactively
# should see the conflict, not hang behind a router that could be mid-spawn
# for a while. Not identical, though -- see teardown_lock_release's own
# comment for the one place these two diverge.
teardown_lock_acquire() {
    mkdir -p -- "$STATE"
    exec {teardown_lock_fd}<>"$LOCK_FILE" || return 1
    if ! flock -n "$teardown_lock_fd"; then
        local pid
        pid="$(cat -- "$LOCK_FILE" 2>/dev/null || true)"
        exec {teardown_lock_fd}>&-
        echo "Error: teardown: postmaster${pid:+" (pid $pid)"} holds the lock; try again shortly." >&2
        return 1
    fi
    # Same courtesy pm_lock_acquire extends: leave our own pid behind so a
    # postmaster that loses the race to us reports an accurate holder
    # rather than whatever pid was last written here.
    printf '%s\n' "$$" > "$LOCK_FILE"
    return 0
}

teardown_lock_release() {
    [[ -n "${teardown_lock_fd:-}" ]] || return 0
    flock -u "$teardown_lock_fd" 2>/dev/null || true
    # Braces scope the redirect to just this close, the same reason
    # teardown_workspace_locked below uses them: a bare `exec {fd}>&-
    # 2>/dev/null` has no command for exec to run, so its `2>/dev/null`
    # would land on the whole rest of the process instead of just this one
    # open. Latent today -- this only runs from the EXIT trap, with nothing
    # after it to lose its stderr -- but the same defect the comment below
    # calls out, left uncorrected here.
    { exec {teardown_lock_fd}>&-; } 2>/dev/null || true
}

# A workspace's own flock (see fs_lock_clone_dir, fork-sandbox-lib.sh) is the
# authoritative liveness signal for it: a live run holds it for its whole
# lifetime, starting BEFORE it touches the workspace's git state at all.
# runs/*.env (fs_pm_find_live_run) is written only after a spawn returns,
# i.e. after a wake may already be cloning or fetching into the workspace,
# so it alone would let a teardown race a run that has started but not yet
# been recorded. No .git yet (the workspace does not exist, or a first
# wake has not created it) means nothing to hold the lock, so there is
# nothing to probe -- not a live run.
teardown_workspace_locked() {
    local ws="$1" fd
    [[ -e "$ws/.git" ]] || return 1
    # A bare `exec {fd}<>file 2>/dev/null` redirects the WHOLE shell's
    # stderr from here on, not just this open -- exec with only
    # redirections and no command applies them to the current shell
    # permanently. Braces scope the redirect to just this open, the same
    # way a subshell would, but without losing the fd for the caller.
    { exec {fd}<>"$ws/.git/fork-sandbox-lock"; } 2>/dev/null || return 1
    if flock -n "$fd"; then
        flock -u "$fd"
        exec {fd}>&-
        return 1
    fi
    exec {fd}>&-
    return 0
}

# Prints "<tid>\t<agent>" for every seat found under the workspace,
# session, or session-state trees, deduped. want_agent="" means any agent
# (the --all sweep); otherwise only that agent's seats.
teardown_find_seats() {
    local want_agent="$1" base d tid agent
    local -A seen=()
    for base in "$PM_WORKSPACES" "$PM_SESSIONS" "$PM_SESSION_STATE"; do
        for d in "$base"/*/*; do
            [[ -e "$d" ]] || continue
            tid="$(basename -- "$(dirname -- "$d")")"
            agent="$(basename -- "$d")"
            [[ -n "$want_agent" && "$agent" != "$want_agent" ]] && continue
            [[ -n "${seen["$tid"$'\t'"$agent"]:-}" ]] && continue
            seen["$tid"$'\t'"$agent"]=1
            printf '%s\t%s\n' "$tid" "$agent"
        done
    done
}

# Tears down one (thread, agent) seat: the workspace clone, the session
# record, and the session state dir. Refuses a seat with a live,
# not-yet-harvested run, naming it, rather than pull a clone out from
# under a running sandbox. Always prints one line for the seat --
# "nothing to remove" is success, not silence, so an operator running
# this interactively sees confirmation either way.
teardown_seat() {
    local tid="$1" agent="$2" run_id
    local -a removed=()
    local ws="$PM_WORKSPACES/$tid/$agent"
    if run_id="$(fs_pm_find_live_run "$agent" "$tid")"; then
        echo "Error: $agent/$tid: refusing, run '$run_id' is still live." >&2
        return 1
    fi
    if teardown_workspace_locked "$ws"; then
        echo "Error: $agent/$tid: refusing, workspace '$ws' is locked by a" >&2
        echo "live run (no runs/*.env for it yet)." >&2
        return 1
    fi
    local sess="$PM_SESSIONS/$tid/$agent"
    local st="$PM_SESSION_STATE/$tid/$agent"
    [[ -e "$ws" ]] && { rm -rf -- "$ws"; removed+=("workspace"); }
    [[ -e "$sess" ]] && { rm -f -- "$sess"; removed+=("session record"); }
    # The record's review-target label (the postmaster's pm_session_target).
    rm -f -- "$PM_SESSIONS/$tid/.targets/$agent"
    [[ -e "$st" ]] && { rm -rf -- "$st"; removed+=("session state"); }
    if (( ${#removed[@]} )); then
        local joined; joined="$(IFS=', '; echo "${removed[*]}")"
        printf '%s/%s: removed %s\n' "$agent" "$tid" "$joined"
    else
        printf '%s/%s: nothing to remove\n' "$agent" "$tid"
    fi
}

cmd_teardown() {
    fs_pm_state_paths
    local agent="" thread=""

    if [[ "${1-}" == "--all" ]]; then
        shift
        if (( $# > 0 )); then
            echo "Error: teardown --all takes no other arguments." >&2
            return 1
        fi
    else
        agent="${1:?Usage: fork-sandbox-fleet.sh teardown <agent> [--thread <id>] | teardown --all}"
        shift
        fleet_validate_name "$agent" || return 1
        while (( $# > 0 )); do
            case "$1" in
                --thread)
                    thread="${2:?Usage: fork-sandbox-fleet.sh teardown <agent> --thread <id>}"
                    fleet_validate_thread "$thread" || return 1
                    shift 2
                    ;;
                *)
                    echo "Error: teardown: unexpected argument '$1'." >&2
                    return 1
                    ;;
            esac
        done
    fi

    local -a seats=()
    if [[ -n "$thread" ]]; then
        seats=("$thread"$'\t'"$agent")
    else
        local line
        while IFS= read -r line; do
            [[ -n "$line" ]] && seats+=("$line")
        done < <(teardown_find_seats "$agent")
    fi

    if (( ${#seats[@]} == 0 )); then
        printf 'nothing to tear down.\n'
        return 0
    fi

    # Held for the whole sweep, not just its lookups: a routing pass that
    # starts partway through would otherwise see whatever half-torn-down
    # state this leaves behind.
    teardown_lock_acquire || return 1
    trap teardown_lock_release EXIT

    local rc=0 seat tid a
    for seat in "${seats[@]}"; do
        IFS=$'\t' read -r tid a <<< "$seat"
        teardown_seat "$tid" "$a" || rc=1
    done
    return "$rc"
}

case "${1-}" in
    -h|--help) usage; exit 0 ;;
    check) shift; cmd_check "$@" ;;
    resolve) shift; cmd_resolve "$@" ;;
    resolve-on-failure) shift; cmd_resolve_on_failure "$@" ;;
    resolve-retry-backoff) shift; cmd_resolve_retry_backoff "$@" ;;
    resolve-triage) shift; cmd_resolve_triage "$@" ;;
    resolve-budget-reserve) shift; cmd_resolve_budget_reserve "$@" ;;
    expand) shift; cmd_expand "$@" ;;
    roster) shift; cmd_roster "$@" ;;
    members) shift; cmd_members "$@" ;;
    teardown) shift; cmd_teardown "$@" ;;
    "")
        usage >&2
        exit 1
        ;;
    *)
        echo "Error: unknown verb '$1'." >&2
        usage >&2
        exit 1
        ;;
esac
