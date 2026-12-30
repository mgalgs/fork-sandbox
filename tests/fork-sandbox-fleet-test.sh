#!/usr/bin/env bash
# fork-sandbox-fleet-test.sh — Exercise fork-sandbox-fleet.sh: check,
# resolve, expand, roster, and the fleet-parse.py plumbing underneath it,
# against throwaway fixtures.
#
# Usage: tests/fork-sandbox-fleet-test.sh
#
# Runs entirely offline against temp FORK_SANDBOX_FLEET_FILE /
# FORK_SANDBOX_PERSONAS_DIR paths -- never the real defaults.

set -uo pipefail

repo_dir="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
fleet="$repo_dir/scripts/fork-sandbox-fleet.sh"
parse="$repo_dir/scripts/fork-sandbox-fleet-parse.py"

pass=0
fail=0
tmpdirs=()

cleanup() {
    local d
    for d in "${tmpdirs[@]-}"; do
        [[ -n "$d" && -d "$d" ]] && rm -rf -- "$d"
    done
}
trap cleanup EXIT

ok() { printf '  ok    %s\n' "$1"; pass=$(( pass + 1 )); }
no() { printf '  FAIL  %s\n' "$1"; [[ -n "${2:-}" ]] && printf '        %s\n' "$2"; fail=$(( fail + 1 )); }

check() {
    local label="$1" expected="$2" actual="$3"
    if [[ "$expected" == "$actual" ]]; then
        ok "$label"
    else
        no "$label" "expected '$expected', got '$actual'"
    fi
}

contains() {
    local label="$1" haystack="$2" needle="$3"
    case "$haystack" in
        *"$needle"*) ok "$label" ;;
        *) no "$label" "'$needle' not found in: $haystack" ;;
    esac
}

refuses() {
    local label="$1"; shift
    local out rc
    out="$("$@" 2>&1)"; rc=$?
    if (( rc == 0 )); then
        no "$label" "it succeeded; output: $out"
    else
        ok "$label"
    fi
}

# Sets $1 to a fresh temp dir and registers it for cleanup. A nameref
# out-param, not a printf-and-capture return: "$(new_root)" would run the
# body in a command-substitution subshell, where "tmpdirs+=" only updates
# the subshell's copy and the dir would never actually get tracked.
new_root() {
    local -n out_ref="$1"
    out_ref="$(mktemp -d)"
    tmpdirs+=("$out_ref")
}

work="$(mktemp -d)"
tmpdirs+=("$work")
cd "$work" || exit 1

printf '== check: clean config ==\n'

new_root FORK_SANDBOX_FLEET_FILE_DIR
export FORK_SANDBOX_FLEET_FILE="$FORK_SANDBOX_FLEET_FILE_DIR/fleet.yaml"
new_root FORK_SANDBOX_PERSONAS_DIR
export FORK_SANDBOX_PERSONAS_DIR

cat > "$FORK_SANDBOX_PERSONAS_DIR/riffler.md" <<'EOF'
---
harness: claude
model: opus
description: reviews riffs
---
Body text, opaque to the registry.
EOF
cat > "$FORK_SANDBOX_PERSONAS_DIR/tuner.md" <<'EOF'
No frontmatter at all, just prose.
EOF
cat > "$FORK_SANDBOX_PERSONAS_DIR/scout.md" <<'EOF'
---
network: sealed
---
EOF

cat > "$FORK_SANDBOX_FLEET_FILE" <<'EOF'
agents:
  riffler:
    model: sonnet
  tuner: {}
  scout:
    harness: pi
lists:
  jam-band:
    members: [riffler, tuner, scout]
EOF

out="$("$fleet" check 2>&1)"; rc=$?
check "check: clean config exits 0" "0" "$rc"
check "check: clean config prints nothing" "" "$out"

printf '\n== check: validation errors ==\n'

bad() {
    # Write a fleet file named bad, expect a `check` refusal containing
    # $2 (and $3, when given -- usually the path that addresses the
    # error). Reuses whatever personas dir is currently exported.
    local label="$1" needle="$2" needle2="${3:-}"
    local badfile="$FORK_SANDBOX_FLEET_FILE_DIR/bad.yaml"
    cat > "$badfile"
    local saved="$FORK_SANDBOX_FLEET_FILE"
    export FORK_SANDBOX_FLEET_FILE="$badfile"
    local err
    if err="$("$fleet" check 2>&1)"; then
        no "$label" "expected a refusal, got exit 0"
    else
        contains "$label" "$err" "$needle"
        [[ -z "$needle2" ]] || contains "$label (addressed by path)" "$err" "$needle2"
    fi
    export FORK_SANDBOX_FLEET_FILE="$saved"
}

bad "unknown key is refused, addressed by path" "unknown key" "agents.riffler.modle" <<'EOF'
agents:
  riffler:
    modle: opus
EOF

bad "uppercase agent name is rejected" "agent names match" <<'EOF'
agents:
  Riffler: {}
EOF

bad "leading-dash agent name is rejected" "agent names match" <<'EOF'
agents:
  -riffler: {}
EOF

bad "agent+list name collision is rejected" "defined as both an agent and a list" <<'EOF'
agents:
  riffler: {}
lists:
  riffler:
    members: [riffler]
EOF

bad "list member naming an undefined agent is rejected" "not a defined agent" <<'EOF'
agents:
  riffler: {}
lists:
  jam-band:
    members: [riffler, nobody]
EOF

bad "list member naming a list is rejected" "lists cannot contain lists" <<'EOF'
agents:
  riffler: {}
lists:
  inner:
    members: [riffler]
  outer:
    members: [inner]
EOF

bad "missing persona file for a declared agent is rejected" "does not exist" <<'EOF'
agents:
  ghost: {}
EOF

bad "absolute persona: value is rejected" "must be a bare filename" <<'EOF'
agents:
  riffler:
    persona: /tmp/elsewhere/x.md
EOF

bad "persona: value with a subdirectory is rejected" "must be a bare filename" <<'EOF'
agents:
  riffler:
    persona: subdir/x.md
EOF

cat > "$FORK_SANDBOX_PERSONAS_DIR/collide.md" <<'EOF'
---
harness: claude
---
EOF
bad "list name colliding with a persona file is rejected" "also makes it a valid agent name" <<'EOF'
agents:
  riffler: {}
lists:
  collide:
    members: [riffler]
EOF
rm -f "$FORK_SANDBOX_PERSONAS_DIR/collide.md"

cat > "$FORK_SANDBOX_PERSONAS_DIR/loner-bad.md" <<'EOF'
---
harness: gpt-9
---
EOF
bad "bare persona file with no fleet.yaml entry is still checked" \
    "takes 'claude', 'pi' or 'codex', not 'gpt-9'" <<'EOF'
agents:
  riffler: {}
EOF
rm -f "$FORK_SANDBOX_PERSONAS_DIR/loner-bad.md"

bad "network sealed with harness claude in the same fleet.yaml entry is rejected" \
    "network 'sealed' requires harness 'pi'" <<'EOF'
agents:
  riffler:
    harness: claude
    network: sealed
EOF

cat > "$FORK_SANDBOX_PERSONAS_DIR/sealed-claude.md" <<'EOF'
---
harness: claude
network: sealed
---
EOF
bad "network sealed with harness claude in frontmatter alone is rejected" \
    "network 'sealed' requires harness 'pi'" <<'EOF'
agents:
  sealed-claude: {}
EOF
rm -f "$FORK_SANDBOX_PERSONAS_DIR/sealed-claude.md"

cat > "$FORK_SANDBOX_PERSONAS_DIR/merged-sealed.md" <<'EOF'
---
harness: pi
network: sealed
---
EOF
bad "network sealed from frontmatter merged with a harness override from fleet.yaml is rejected" \
    "network 'sealed' requires harness 'pi'" <<'EOF'
agents:
  merged-sealed:
    harness: claude
EOF
rm -f "$FORK_SANDBOX_PERSONAS_DIR/merged-sealed.md"

bad "a claude seat's thinking must be a claude --effort level" \
    "on a claude seat this is the --effort level" "agents.riffler.thinking" <<'EOF'
agents:
  riffler:
    thinking: medium-ish
EOF

bad "an unset harness is claude, so its thinking is checked too" \
    "on a claude seat this is the --effort level" "agents.tuner.thinking" <<'EOF'
agents:
  tuner:
    thinking: "off"
EOF

# effort_good <label> <fleet yaml on stdin>: `check` accepts it.
effort_good() {
    local goodfile="$FORK_SANDBOX_FLEET_FILE_DIR/good.yaml" out saved="$FORK_SANDBOX_FLEET_FILE"
    cat > "$goodfile"
    out="$(FORK_SANDBOX_FLEET_FILE="$goodfile" "$fleet" check 2>&1)"
    check "$1" "0:" "$?:$out"
}
effort_good "a claude seat takes every --effort level as thinking" <<'EOF'
agents:
  riffler:
    thinking: xhigh
  tuner:
    thinking: max
EOF
effort_good "a pi seat's thinking is not an --effort level and is not checked as one" <<'EOF'
agents:
  scout:
    harness: pi
    thinking: minimal
EOF

bad "wake-on-cc must be a YAML boolean, not a string" \
    "agents.riffler.wake-on-cc: must be a YAML boolean" <<'EOF'
agents:
  riffler:
    wake-on-cc: "yes"
EOF

bad "refresh-at must match fork-sandbox.sh's --refresh-at grammar" \
    "agents.riffler.refresh-at: must be a fraction" <<'EOF'
agents:
  riffler:
    refresh-at: soon
EOF

printf '\n== check: handler:exec schema ==\n'

bad "a handler value other than 'exec' is refused" \
    "agents.riffler.handler: takes 'exec', not 'foo'" <<'EOF'
agents:
  riffler:
    handler: foo
    command: some-handler
EOF

bad "handler seat naming a persona is refused" \
    "agents.riffler.persona: not allowed alongside 'handler: exec'" <<'EOF'
agents:
  riffler:
    handler: exec
    command: some-handler
    persona: does-not-exist.md
EOF

bad "handler seat naming refresh-at is refused" \
    "agents.riffler.refresh-at: not allowed alongside 'handler: exec'" <<'EOF'
agents:
  riffler:
    handler: exec
    command: some-handler
    refresh-at: 0.5
EOF

bad "handler seat naming harness is refused" \
    "agents.riffler.harness: not allowed alongside 'handler: exec'" <<'EOF'
agents:
  riffler:
    handler: exec
    command: some-handler
    harness: pi
EOF

bad "command without handler is refused" \
    "agents.riffler.handler: 'command' requires 'handler: exec'" <<'EOF'
agents:
  riffler:
    command: some-handler
EOF

bad "handler without command is refused" \
    "agents.riffler.command: required when 'handler' is set" <<'EOF'
agents:
  riffler:
    handler: exec
EOF

bad "a command containing a path separator is refused" \
    "must be a bare command name" <<'EOF'
agents:
  riffler:
    handler: exec
    command: sub/dir/handler
EOF

new_root HANDLERS_TEST_DIR
export FORK_SANDBOX_HANDLERS_DIR="$HANDLERS_TEST_DIR"

# riffler.md's fixture frontmatter (harness/model, set at the top of this
# file) is exactly the stale-LLM-persona-on-a-handler-seat shape `check`
# now refuses -- swap it out for the duration of these handler-command
# tests so they exercise command resolution, not that refusal.
saved_riffler_md_for_handlers="$(cat "$FORK_SANDBOX_PERSONAS_DIR/riffler.md")"
rm -f -- "$FORK_SANDBOX_PERSONAS_DIR/riffler.md"

bad "a handler command that does not exist on disk is refused" \
    "does not exist" <<'EOF'
agents:
  riffler:
    handler: exec
    command: nonexistent-handler
EOF

printf '#!/bin/sh\n' > "$HANDLERS_TEST_DIR/unexecutable-handler"
chmod -x "$HANDLERS_TEST_DIR/unexecutable-handler"
bad "a handler command that exists but is not executable is refused" \
    "is not executable" <<'EOF'
agents:
  riffler:
    handler: exec
    command: unexecutable-handler
EOF

mkdir -p "$HANDLERS_TEST_DIR/dir-handler"
bad "a handler command that is a directory is refused" \
    "is not a regular file" <<'EOF'
agents:
  riffler:
    handler: exec
    command: dir-handler
EOF

printf '#!/bin/sh\n' > "$HANDLERS_TEST_DIR/real-handler"
chmod +x "$HANDLERS_TEST_DIR/real-handler"
saved_fleet_for_handlers_dir="$(cat "$FORK_SANDBOX_FLEET_FILE")"
cat > "$FORK_SANDBOX_FLEET_FILE" <<'EOF'
agents:
  riffler:
    handler: exec
    command: real-handler
EOF
check "a handler command that exists and is executable passes check" "0" \
    "$("$fleet" check >/dev/null 2>&1; echo $?)"
printf '%s\n' "$saved_fleet_for_handlers_dir" > "$FORK_SANDBOX_FLEET_FILE"
printf '%s\n' "$saved_riffler_md_for_handlers" > "$FORK_SANDBOX_PERSONAS_DIR/riffler.md"

unset FORK_SANDBOX_HANDLERS_DIR

saved_riffler_md="$(cat "$FORK_SANDBOX_PERSONAS_DIR/riffler.md")"
cat > "$FORK_SANDBOX_PERSONAS_DIR/riffler.md" <<'EOF'
---
harness: pi
model: some-model
thinking: high
refresh-at: 0.5
---
EOF
bad "a handler seat with a stale LLM persona file is refused, not silently ignored" \
    "not allowed alongside 'handler: exec'" <<'EOF'
agents:
  riffler:
    handler: exec
    command: real-handler
EOF
printf '%s\n' "$saved_riffler_md" > "$FORK_SANDBOX_PERSONAS_DIR/riffler.md"

cat > "$FORK_SANDBOX_PERSONAS_DIR/riffler.md" <<'EOF'
---
handler: exec
---
EOF
bad "handler in persona frontmatter is refused as an unknown key" \
    "frontmatter.handler: unknown key" <<'EOF'
agents:
  riffler: {}
EOF
printf '%s\n' "$saved_riffler_md" > "$FORK_SANDBOX_PERSONAS_DIR/riffler.md"

bad "an agent named 'all' is refused, naming the reservation" \
    "is reserved" "agents.all" <<'EOF'
agents:
  riffler: {}
  all: {}
EOF

bad "a list named 'all' is refused, naming the reservation" \
    "is reserved" "lists.all" <<'EOF'
agents:
  riffler: {}
lists:
  all:
    members: [riffler]
EOF

cat > "$FORK_SANDBOX_PERSONAS_DIR/all.md" <<'EOF'
---
harness: claude
---
EOF
bad "a bare all.md persona file is refused, naming the reservation" \
    "is reserved" "all.md" <<'EOF'
agents:
  riffler: {}
EOF
rm -f "$FORK_SANDBOX_PERSONAS_DIR/all.md"

# shellcheck disable=SC2016  # deliberately literal -- the heading names
# the $USER-conditional case this section refutes, not a expansion to run.
printf '\n== "operator" is always reserved (not $USER-conditional) ==\n'

bad "an agent named 'operator' is refused, naming the reservation" \
    "is reserved" "agents.operator" <<'EOF'
agents:
  riffler: {}
  operator: {}
EOF

bad "a list named 'operator' is refused, naming the reservation" \
    "is reserved" "lists.operator" <<'EOF'
agents:
  riffler: {}
lists:
  operator:
    members: [riffler]
EOF

cat > "$FORK_SANDBOX_PERSONAS_DIR/operator.md" <<'EOF'
---
harness: claude
---
EOF
bad "a bare operator.md persona file is refused, naming the reservation" \
    "is reserved" "operator.md" <<'EOF'
agents:
  riffler: {}
EOF
rm -f "$FORK_SANDBOX_PERSONAS_DIR/operator.md"

(
    export USER=collider
    out="$("$fleet" check 2>&1)"; rc=$?
    check "check: \$USER no longer affects reservation at all (clean config still exits 0)" "0" "$rc"
    check "check: \$USER no longer affects reservation at all (no output)" "" "$out"
)

badfile="$FORK_SANDBOX_FLEET_FILE_DIR/bad.yaml"
cat > "$badfile" <<'EOF'
agents:
  Riffler:
    modle: opus
lists:
  jam-band:
    members: [nobody]
EOF
saved="$FORK_SANDBOX_FLEET_FILE"
export FORK_SANDBOX_FLEET_FILE="$badfile"
multi_err="$("$fleet" check 2>&1)"; multi_rc=$?
check "multiple errors: exits 1" "1" "$multi_rc"
contains "multiple errors: reports the bad name" "$multi_err" "agent names match"
contains "multiple errors: reports the bad list member" "$multi_err" "not a defined agent"
check "multiple errors: reports more than one line" "1" "$(( $(wc -l <<< "$multi_err") > 1 ))"
export FORK_SANDBOX_FLEET_FILE="$saved"

printf '\n== resolve ==\n'

resolve_lines() {
    # Reads the twenty-three-line contract into named globals for
    # assertions. services and on-silence are read only to reach protocol.
    # shellcheck disable=SC2034
    { read -r r_harness; read -r r_model; read -r r_thinking; read -r r_network; \
      read -r r_persona; read -r r_description; read -r r_wake_on_cc; \
      read -r r_refresh_at; read -r r_triage; read -r r_preset; \
      read -r r_handler; read -r r_command; read -r r_backend; \
      read -r r_endpoint; read -r r_grant; read -r r_review_target; \
      read -r r_wake_when; read -r r_services; read -r r_on_silence; \
      read -r r_protocol; read -r r_pipelines; read -r r_review_brief; \
      read -r r_finalize; \
    } < <("$fleet" resolve "$1")
}

resolve_lines riffler
check "resolve: model comes from fleet.yaml (overrides frontmatter)" "sonnet" "$r_model"
check "resolve: harness falls back to frontmatter" "claude" "$r_harness"
check "resolve: description falls back to frontmatter" "reviews riffs" "$r_description"
check "resolve: thinking is empty when unset anywhere" "" "$r_thinking"
check "resolve: persona path is under the personas dir" "$FORK_SANDBOX_PERSONAS_DIR/riffler.md" "$r_persona"

resolve_lines scout
check "resolve: harness from fleet.yaml overrides nothing when frontmatter lacks it" "pi" "$r_harness"
check "resolve: network from frontmatter-only persona" "sealed" "$r_network"

resolve_lines tuner
check "resolve: all-empty agent, harness empty" "" "$r_harness"
check "resolve: all-empty agent, model empty" "" "$r_model"
check "resolve: all-empty agent, network empty" "" "$r_network"
check "resolve: all-empty agent, description empty" "" "$r_description"
check "resolve: all-empty agent, wake-on-cc empty" "" "$r_wake_on_cc"
check "resolve: all-empty agent, refresh-at empty" "" "$r_refresh_at"
check "resolve: all-empty agent, triage empty" "" "$r_triage"
check "resolve: all-empty agent, preset empty" "" "$r_preset"
check "resolve: all-empty agent, handler empty" "" "$r_handler"
check "resolve: all-empty agent, command empty" "" "$r_command"
check "resolve: all-empty agent, backend empty" "" "$r_backend"
check "resolve: all-empty agent, endpoint empty" "" "$r_endpoint"
check "resolve: all-empty agent, grant empty" "" "$r_grant"
check "resolve: all-empty agent, review-target empty" "" "$r_review_target"
check "resolve: all-empty agent, wake-when empty" "" "$r_wake_when"
check "resolve: all-empty agent, protocol empty" "" "$r_protocol"
check "resolve: all-empty agent, pipelines empty" "" "$r_pipelines"
check "resolve: all-empty agent, review-brief empty" "" "$r_review_brief"
check "resolve: all-empty agent, finalize empty" "" "$r_finalize"
check "resolve: all-empty agent still resolves a persona path" "$FORK_SANDBOX_PERSONAS_DIR/tuner.md" "$r_persona"

# Piped, not captured via $(...): command substitution strips trailing
# newlines, which would silently swallow the count when the last field
# (finalize) is empty, as it is for tuner.
check "resolve: output is exactly twenty-three lines" "23" "$("$fleet" resolve tuner | wc -l)"

printf '\n== resolve: wake-on-cc / refresh-at ==\n'

cat > "$FORK_SANDBOX_PERSONAS_DIR/observer.md" <<'EOF'
---
wake-on-cc: false
refresh-at: 0.75
---
EOF
cat > "$FORK_SANDBOX_FLEET_FILE" <<'EOF'
agents:
  riffler:
    model: sonnet
  tuner: {}
  scout:
    harness: pi
  observer: {}
  loud:
    wake-on-cc: true
    refresh-at: 4000
lists:
  jam-band:
    members: [riffler, tuner, scout]
EOF

resolve_lines observer
check "resolve: wake-on-cc from frontmatter alone" "false" "$r_wake_on_cc"
check "resolve: refresh-at from frontmatter alone" "0.75" "$r_refresh_at"

cat > "$FORK_SANDBOX_PERSONAS_DIR/loud.md" <<'EOF'
---
wake-on-cc: false
refresh-at: 0.1
---
EOF
resolve_lines loud
check "resolve: wake-on-cc from fleet.yaml overrides frontmatter" "true" "$r_wake_on_cc"
check "resolve: refresh-at from fleet.yaml overrides frontmatter" "4000" "$r_refresh_at"

refuses "resolve: unknown agent exits nonzero" "$fleet" resolve nosuchagent

printf '\n== resolve: triage (per-agent opt-out) ==\n'

# Snapshot the fleet file / observer persona as the wake-on-cc section
# above left them, so this section can freely rewrite both and restore
# them exactly afterward -- the "== expand ==" section right after this
# one depends on the observer/loud fixtures still being in place.
saved_fleet_yaml="$(cat "$FORK_SANDBOX_FLEET_FILE")"
saved_observer_md="$(cat "$FORK_SANDBOX_PERSONAS_DIR/observer.md")"

cat > "$FORK_SANDBOX_PERSONAS_DIR/observer.md" <<'EOF'
---
wake-on-cc: false
refresh-at: 0.75
triage: false
---
EOF
resolve_lines observer
check "resolve: triage from frontmatter alone" "false" "$r_triage"

cat > "$FORK_SANDBOX_FLEET_FILE" <<'EOF'
agents:
  quiet:
    triage: true
EOF
cat > "$FORK_SANDBOX_PERSONAS_DIR/quiet.md" <<'EOF'
---
triage: false
---
EOF
resolve_lines quiet
check "resolve: triage from fleet.yaml overrides frontmatter" "true" "$r_triage"
rm -f "$FORK_SANDBOX_PERSONAS_DIR/quiet.md"

printf '%s\n' "$saved_fleet_yaml" > "$FORK_SANDBOX_FLEET_FILE"
printf '%s\n' "$saved_observer_md" > "$FORK_SANDBOX_PERSONAS_DIR/observer.md"

printf '\n== check: triage validation ==\n'

bad "per-agent triage must be a YAML boolean, not a string" \
    "agents.riffler.triage: must be a YAML boolean" <<'EOF'
agents:
  riffler:
    triage: "no"
EOF

bad "unknown top-level key still refused, now naming triage as valid" \
    "unknown top-level key 'bogus'" <<'EOF'
bogus: 1
agents:
  riffler: {}
EOF

bad "top-level triage block must be a mapping" \
    "triage: must be a mapping of harness/model" <<'EOF'
triage: nope
agents:
  riffler: {}
EOF

bad "top-level triage block rejects an unknown sub-key" \
    "triage.bogus: unknown key" <<'EOF'
triage:
  bogus: 1
agents:
  riffler: {}
EOF

bad "top-level triage block has no network key -- it is derived from harness" \
    "triage.network: unknown key" <<'EOF'
triage:
  harness: pi
  network: sealed
agents:
  riffler: {}
EOF

bad "top-level triage block rejects codex -- only claude and pi are wired up" \
    "triage.harness: takes 'claude' or 'pi'" <<'EOF'
triage:
  harness: codex
agents:
  riffler: {}
EOF

printf '\n== resolve-triage: the classifier seat, separate from any agent ==\n'

cat > "$FORK_SANDBOX_FLEET_FILE" <<'EOF'
agents:
  riffler: {}
EOF
# Piped, not captured via $(...): command substitution strips trailing
# newlines, which would silently swallow the count when every line is
# empty, as they all are here (no top-level `triage:` block at all).
check "resolve-triage: no top-level block, output is exactly two lines" \
    "2" "$("$fleet" resolve-triage | wc -l)"
check "resolve-triage: no top-level block, harness is empty" "" \
    "$("$fleet" resolve-triage | sed -n 1p)"

cat > "$FORK_SANDBOX_FLEET_FILE" <<'EOF'
triage: {}
agents:
  riffler: {}
EOF
triage_out2="$("$fleet" resolve-triage)"
check "resolve-triage: empty block defaults to claude harness, no model default" \
    "$(printf 'claude\n')" "$triage_out2"

cat > "$FORK_SANDBOX_FLEET_FILE" <<'EOF'
triage:
  harness: pi
  model: qwen2.5-coder
agents:
  riffler: {}
EOF
triage_out3="$("$fleet" resolve-triage)"
check "resolve-triage: explicit block overrides defaults" \
    "$(printf 'pi\nqwen2.5-coder')" "$triage_out3"

printf '%s\n' "$saved_fleet_yaml" > "$FORK_SANDBOX_FLEET_FILE"

printf '\n== budget-reserve: the per-thread spawn reserve ==\n'

saved_fleet_for_reserve="$(cat "$FORK_SANDBOX_FLEET_FILE")"

cat > "$FORK_SANDBOX_FLEET_FILE" <<'EOF'
agents:
  riffler: {}
  tuner: {}
EOF
check "budget-reserve: no block, output is exactly two lines" \
    "2" "$("$fleet" resolve-budget-reserve | wc -l)"
check "budget-reserve: no block, both lines are empty" "" \
    "$("$fleet" resolve-budget-reserve | tr -d '\n')"

cat > "$FORK_SANDBOX_FLEET_FILE" <<'EOF'
budget-reserve:
  spawns: 4
  agents: [riffler, tuner]
agents:
  riffler: {}
  tuner: {}
lists:
  band:
    members: [riffler]
EOF
check "budget-reserve: a valid block passes check" "0" \
    "$("$fleet" check >/dev/null 2>&1; echo $?)"
check "budget-reserve: resolves spawns, then comma-joined agents" \
    "$(printf '4\nriffler,tuner')" "$("$fleet" resolve-budget-reserve)"
check "budget-reserve: the dump carries it as two lines" \
    "$(printf 'budget_reserve\tspawns\t4\nbudget_reserve\tagents\triffler,tuner')" \
    "$(python3 "$parse" dump "$FORK_SANDBOX_FLEET_FILE" fleet.yaml | grep '^budget_reserve')"

cat > "$FORK_SANDBOX_FLEET_FILE" <<'EOF'
budget-reserve:
  spawns: 1
  agents:
    - tuner
    - tuner
agents:
  riffler: {}
  tuner: {}
EOF
check "budget-reserve: a repeated agent is listed once" \
    "$(printf '1\ntuner')" "$("$fleet" resolve-budget-reserve)"

for badspawns in 0 -1 4.5 four "'4'" true "[4]"; do
    printf 'budget-reserve:\n  spawns: %s\n  agents: [riffler]\nagents:\n  riffler: {}\n' \
        "$badspawns" > "$FORK_SANDBOX_FLEET_FILE"
    out="$("$fleet" check 2>&1)"; rc=$?
    if (( rc != 0 )) && [[ "$out" == *"budget-reserve.spawns: must be a positive integer"* ]]; then
        ok "budget-reserve: refuses spawns [$badspawns]"
    else
        no "budget-reserve: refuses spawns [$badspawns]" "rc=$rc out=$out"
    fi
done

bad "budget-reserve: an empty agents list is refused" \
    "budget-reserve.agents: must be a non-empty list" <<'EOF'
budget-reserve:
  spawns: 2
  agents: []
agents:
  riffler: {}
EOF

bad "budget-reserve: a non-list agents is refused" \
    "budget-reserve.agents: must be a non-empty list" <<'EOF'
budget-reserve:
  spawns: 2
  agents: riffler
agents:
  riffler: {}
EOF

bad "budget-reserve: an undeclared agent is refused" \
    "'ghost' is not a defined agent" <<'EOF'
budget-reserve:
  spawns: 2
  agents: [riffler, ghost]
agents:
  riffler: {}
EOF

bad "budget-reserve: an empty agents entry is refused" \
    "budget-reserve.agents[1]: empty value" <<'EOF'
budget-reserve:
  spawns: 2
  agents: [riffler, '']
agents:
  riffler: {}
EOF

bad "budget-reserve: a list name is refused" \
    "'band' names a list" <<'EOF'
budget-reserve:
  spawns: 2
  agents: [band]
agents:
  riffler: {}
lists:
  band:
    members: [riffler]
EOF

bad "budget-reserve: a reserved name is refused (all)" \
    "'all' is reserved" <<'EOF'
budget-reserve:
  spawns: 2
  agents: [all]
agents:
  riffler: {}
EOF

bad "budget-reserve: a reserved name is refused (operator)" \
    "'operator' is reserved" <<'EOF'
budget-reserve:
  spawns: 2
  agents: [operator]
agents:
  riffler: {}
EOF

bad "budget-reserve: an unknown key is refused" \
    "budget-reserve.window: unknown key" <<'EOF'
budget-reserve:
  spawns: 2
  agents: [riffler]
  window: 5
agents:
  riffler: {}
EOF

bad "budget-reserve: spawns is required" \
    "budget-reserve.spawns: required" <<'EOF'
budget-reserve:
  agents: [riffler]
agents:
  riffler: {}
EOF

bad "budget-reserve: agents is required" \
    "budget-reserve.agents: required" <<'EOF'
budget-reserve:
  spawns: 2
agents:
  riffler: {}
EOF

bad "budget-reserve: a bare key with no value is refused" \
    "budget-reserve: must be a mapping" <<'EOF'
budget-reserve:
agents:
  riffler: {}
EOF

printf '%s\n' "$saved_fleet_for_reserve" > "$FORK_SANDBOX_FLEET_FILE"

printf '\n== preset ==\n'

new_root PRESETS_TEST_DIR
export FORK_SANDBOX_PRESETS_DIR="$PRESETS_TEST_DIR"
cat > "$PRESETS_TEST_DIR/deep.yaml" <<'EOF'
agents:
  coder: {harness: claude}
pipeline:
  - action: code
    agent: coder
EOF

bad "a claude seat with a preset cannot set thinking" \
    "a claude seat with a preset cannot set thinking" <<'EOF'
agents:
  riffler:
    preset: deep
    thinking: high
EOF

bad "preset name shape is refused (path-shaped)" \
    "preset names match" <<'EOF'
agents:
  riffler:
    preset: foo/bar
EOF

bad "preset name shape is refused (uppercase)" \
    "preset names match" <<'EOF'
agents:
  riffler:
    preset: Deep
EOF

bad "preset alongside handler:exec is refused" \
    "not allowed alongside 'handler: exec'" <<'EOF'
agents:
  riffler:
    handler: exec
    command: real-handler
    preset: deep
EOF

saved_fleet_for_preset="$(cat "$FORK_SANDBOX_FLEET_FILE")"
cat > "$FORK_SANDBOX_FLEET_FILE" <<'EOF'
agents:
  riffler:
    preset: deep
  tuner: {}
  scout:
    harness: pi
lists:
  jam-band:
    members: [riffler, tuner, scout]
EOF
check "preset: an existing preset file passes check" "0" \
    "$("$fleet" check >/dev/null 2>&1; echo $?)"

resolve_lines riffler
check "preset: fleet.yaml preset resolves" "deep" "$r_preset"

saved_riffler_md_for_preset="$(cat "$FORK_SANDBOX_PERSONAS_DIR/riffler.md")"
cat > "$FORK_SANDBOX_PERSONAS_DIR/riffler.md" <<'EOF'
---
harness: claude
model: opus
description: reviews riffs
preset: shallow
---
Body text, opaque to the registry.
EOF
resolve_lines riffler
check "preset: fleet.yaml preset overrides frontmatter preset" "deep" "$r_preset"

cat > "$FORK_SANDBOX_FLEET_FILE" <<'EOF'
agents:
  riffler: {}
  tuner: {}
  scout:
    harness: pi
lists:
  jam-band:
    members: [riffler, tuner, scout]
EOF
resolve_lines riffler
check "preset: frontmatter-only preset resolves when fleet.yaml sets none" \
    "shallow" "$r_preset"
check "preset: frontmatter-only preset fails check when the file does not exist" \
    "1" "$("$fleet" check >/dev/null 2>&1; echo $?)"
printf '%s\n' "$saved_riffler_md_for_preset" > "$FORK_SANDBOX_PERSONAS_DIR/riffler.md"

cat > "$FORK_SANDBOX_FLEET_FILE" <<'EOF'
agents:
  riffler:
    preset: nonexistent
  tuner: {}
  scout:
    harness: pi
lists:
  jam-band:
    members: [riffler, tuner, scout]
EOF
preset_err="$("$fleet" check 2>&1)"; preset_rc=$?
check "preset: nonexistent preset fails check" "1" "$preset_rc"
contains "preset: nonexistent preset error names the agent path" "$preset_err" "agents.riffler.preset"
contains "preset: nonexistent preset error names the missing file" "$preset_err" "$PRESETS_TEST_DIR/nonexistent.yaml"

# A directory sitting at <name>.yaml must fail `check` exactly like a missing
# file: fork-sandbox.sh's own --preset resolution tests `-f`, and `check` has
# to refuse the same shape or a seat can pass `fleet check` here and then
# fail its first wake at launch.
mkdir -p "$PRESETS_TEST_DIR/dirpreset.yaml"
cat > "$FORK_SANDBOX_FLEET_FILE" <<'EOF'
agents:
  riffler:
    preset: dirpreset
  tuner: {}
  scout:
    harness: pi
lists:
  jam-band:
    members: [riffler, tuner, scout]
EOF
preset_dir_err="$("$fleet" check 2>&1)"; preset_dir_rc=$?
check "preset: a directory at <name>.yaml fails check" "1" "$preset_dir_rc"
contains "preset: directory-preset error names the agent path" "$preset_dir_err" "agents.riffler.preset"
rm -rf "$PRESETS_TEST_DIR/dirpreset.yaml"

# A preset name with no file that parses as a --pipeline spec (see
# fork-sandbox-pipeline-spec.py) must pass check the same way a file would
# -- fork-sandbox.sh's own --preset falls back to running it as one, and a
# fleet seat naming a spec is exercising that same fallback.
cat > "$FORK_SANDBOX_FLEET_FILE" <<'EOF'
agents:
  riffler:
    preset: ropus
  tuner: {}
  scout:
    harness: pi
lists:
  jam-band:
    members: [riffler, tuner, scout]
EOF
check "preset: a --pipeline spec with no file passes check" "0" \
    "$("$fleet" check >/dev/null 2>&1; echo $?)"
resolve_lines riffler
check "preset: the spec-preset itself still resolves as its bare name" "ropus" "$r_preset"

# A name that is neither a preset file nor a valid spec still fails, with
# the same file-not-found error as before -- the fallback only widens what
# counts as found, it never widens what "not found" means.
cat > "$FORK_SANDBOX_FLEET_FILE" <<'EOF'
agents:
  riffler:
    preset: nonexistent
  tuner: {}
  scout:
    harness: pi
lists:
  jam-band:
    members: [riffler, tuner, scout]
EOF
preset_spec_err="$("$fleet" check 2>&1)"; preset_spec_rc=$?
check "preset: a name that is neither a file nor a spec still fails check" \
    "1" "$preset_spec_rc"
contains "preset: its error still names the missing file" "$preset_spec_err" \
    "$PRESETS_TEST_DIR/nonexistent.yaml"

printf '%s\n' "$saved_fleet_for_preset" > "$FORK_SANDBOX_FLEET_FILE"
unset FORK_SANDBOX_PRESETS_DIR

printf '\n== protocol ==\n'

new_root PROMPTS_TEST_DIR
export FORK_SANDBOX_PROMPTS_DIR="$PROMPTS_TEST_DIR"
printf '\nShared protocol text.\n' > "$PROMPTS_TEST_DIR/protocol-reviewer.md"
saved_fleet_for_protocol="$(cat "$FORK_SANDBOX_FLEET_FILE")"
saved_riffler_md_for_protocol="$(cat "$FORK_SANDBOX_PERSONAS_DIR/riffler.md")"

bad "protocol: a path-shaped name is refused" \
    "must be a bare protocol name" "agents.riffler.protocol" <<'EOF'
agents:
  riffler:
    protocol: sub/reviewer
EOF

bad "protocol: a '..' name is refused" \
    "must be a bare protocol name" "agents.riffler.protocol" <<'EOF'
agents:
  riffler:
    protocol: ..
EOF

bad "protocol: refused alongside handler: exec" \
    "not allowed alongside 'handler: exec'" "agents.riffler.protocol" <<'EOF'
agents:
  riffler:
    handler: exec
    command: real-handler
    protocol: reviewer
EOF

cat > "$FORK_SANDBOX_FLEET_FILE" <<'EOF'
agents:
  riffler:
    protocol: reviewer
  tuner: {}
  scout:
    harness: pi
lists:
  jam-band:
    members: [riffler, tuner, scout]
EOF
check "protocol: an existing protocol file passes check" "0" \
    "$("$fleet" check >/dev/null 2>&1; echo $?)"
resolve_lines riffler
check "protocol: fleet.yaml protocol resolves as its bare name" "reviewer" "$r_protocol"

cat > "$FORK_SANDBOX_FLEET_FILE" <<'EOF'
agents:
  riffler:
    protocol: absent
  tuner: {}
  scout:
    harness: pi
lists:
  jam-band:
    members: [riffler, tuner, scout]
EOF
protocol_err="$("$fleet" check 2>&1)"; protocol_rc=$?
check "protocol: a missing protocol file fails check" "1" "$protocol_rc"
contains "protocol: the error names the seat" "$protocol_err" "agents.riffler.protocol"
contains "protocol: the error names the missing path" "$protocol_err" \
    "$PROMPTS_TEST_DIR/protocol-absent.md"

# The prompts dir follows FORK_SANDBOX_CONFIG_DIR when FORK_SANDBOX_PROMPTS_DIR
# is unset -- the same chain the postmaster reads its kit overlay through.
new_root PROTOCOL_CONFIG_DIR
mkdir -p "$PROTOCOL_CONFIG_DIR/prompts"
check "protocol: unset prompts dir falls back to the config dir (missing)" "1" \
    "$(env -u FORK_SANDBOX_PROMPTS_DIR FORK_SANDBOX_CONFIG_DIR="$PROTOCOL_CONFIG_DIR" \
        "$fleet" check >/dev/null 2>&1; echo $?)"
: > "$PROTOCOL_CONFIG_DIR/prompts/protocol-absent.md"
check "protocol: unset prompts dir falls back to the config dir (present)" "0" \
    "$(env -u FORK_SANDBOX_PROMPTS_DIR FORK_SANDBOX_CONFIG_DIR="$PROTOCOL_CONFIG_DIR" \
        "$fleet" check >/dev/null 2>&1; echo $?)"

cat > "$FORK_SANDBOX_PERSONAS_DIR/riffler.md" <<'EOF'
---
harness: claude
model: opus
description: reviews riffs
protocol: other
---
Body text, opaque to the registry.
EOF
cat > "$FORK_SANDBOX_FLEET_FILE" <<'EOF'
agents:
  riffler:
    protocol: reviewer
  tuner: {}
  scout:
    harness: pi
lists:
  jam-band:
    members: [riffler, tuner, scout]
EOF
resolve_lines riffler
check "protocol: fleet.yaml protocol overrides frontmatter protocol" "reviewer" "$r_protocol"
check "protocol: an overridden frontmatter protocol is not checked for a file" "0" \
    "$("$fleet" check >/dev/null 2>&1; echo $?)"

cat > "$FORK_SANDBOX_FLEET_FILE" <<'EOF'
agents:
  riffler: {}
  tuner: {}
  scout:
    harness: pi
lists:
  jam-band:
    members: [riffler, tuner, scout]
EOF
resolve_lines riffler
check "protocol: frontmatter-only protocol resolves when fleet.yaml sets none" \
    "other" "$r_protocol"
protocol_fm_err="$("$fleet" check 2>&1)"; protocol_fm_rc=$?
check "protocol: frontmatter-only protocol fails check when the file does not exist" \
    "1" "$protocol_fm_rc"
contains "protocol: frontmatter-only error names the missing path" "$protocol_fm_err" \
    "$PROMPTS_TEST_DIR/protocol-other.md"

cat > "$FORK_SANDBOX_PERSONAS_DIR/riffler.md" <<'EOF'
---
protocol: ../reviewer
---
Body text, opaque to the registry.
EOF
protocol_fm_err="$("$fleet" check 2>&1)"; protocol_fm_rc=$?
check "protocol: a path-shaped frontmatter protocol fails check" "1" "$protocol_fm_rc"
contains "protocol: the frontmatter shape error says why" "$protocol_fm_err" \
    "must be a bare protocol name"

# A persona file with no fleet.yaml entry is an agent too, and its
# frontmatter protocol is checked the same way.
printf '%s\n' "$saved_riffler_md_for_protocol" > "$FORK_SANDBOX_PERSONAS_DIR/riffler.md"
cat > "$FORK_SANDBOX_PERSONAS_DIR/loner.md" <<'EOF'
---
protocol: missing-one
---
Loner body.
EOF
protocol_loner_err="$("$fleet" check 2>&1)"; protocol_loner_rc=$?
check "protocol: a bare persona's missing protocol file fails check" "1" "$protocol_loner_rc"
contains "protocol: the bare persona's error names it" "$protocol_loner_err" \
    "agents.loner.protocol"
rm -f "$FORK_SANDBOX_PERSONAS_DIR/loner.md"

printf '%s\n' "$saved_fleet_for_protocol" > "$FORK_SANDBOX_FLEET_FILE"
unset FORK_SANDBOX_PROMPTS_DIR

printf '\n== backend ==\n'

saved_fleet_for_backend="$(cat "$FORK_SANDBOX_FLEET_FILE")"
saved_riffler_md_for_backend="$(cat "$FORK_SANDBOX_PERSONAS_DIR/riffler.md")"

cat > "$FORK_SANDBOX_FLEET_FILE" <<'EOF'
agents:
  riffler:
    backend: local
EOF
check "backend: local seat passes check" "0" \
    "$("$fleet" check >/dev/null 2>&1; echo $?)"
resolve_lines riffler
check "backend: local resolves verbatim" "local" "$r_backend"

cat > "$FORK_SANDBOX_FLEET_FILE" <<'EOF'
agents:
  riffler:
    backend: k8s
EOF
check "backend: k8s seat (legal harness/network/no-preset) passes check" "0" \
    "$("$fleet" check >/dev/null 2>&1; echo $?)"
resolve_lines riffler
check "backend: k8s resolves verbatim" "k8s" "$r_backend"

bad "backend garbage value is refused" "takes 'local' or 'k8s'" <<'EOF'
agents:
  riffler:
    backend: garbage
EOF

cat > "$FORK_SANDBOX_FLEET_FILE" <<'EOF'
agents:
  riffler:
    backend: k8s
    endpoint: preview-pr-7
EOF
check "endpoint with backend k8s passes check" "0" \
    "$("$fleet" check >/dev/null 2>&1; echo $?)"
resolve_lines riffler
check "endpoint resolves verbatim" "preview-pr-7" "$r_endpoint"

bad "endpoint shape is refused (uppercase)" "takes a name matching" <<'EOF'
agents:
  riffler:
    backend: k8s
    endpoint: Preview-PR-7
EOF

bad "endpoint without backend k8s is refused" \
    "endpoint: only valid with 'backend: k8s'" <<'EOF'
agents:
  riffler:
    endpoint: preview-pr-7
EOF

cat > "$FORK_SANDBOX_FLEET_FILE" <<'EOF'
agents:
  riffler:
    backend: k8s
    grant: required
EOF
check "grant: required with backend k8s passes check" "0" \
    "$("$fleet" check >/dev/null 2>&1; echo $?)"
resolve_lines riffler
check "grant resolves verbatim" "required" "$r_grant"

bad "grant takes required" "takes 'required'" <<'EOF'
agents:
  riffler:
    backend: k8s
    grant: nonsense
EOF

bad "grant without backend k8s is refused" \
    "grant: only valid with 'backend: k8s'" <<'EOF'
agents:
  riffler:
    grant: required
EOF

bad "handler seat naming backend is refused" \
    "agents.riffler.backend: not allowed alongside 'handler: exec'" <<'EOF'
agents:
  riffler:
    handler: exec
    command: some-handler
    backend: k8s
EOF

cat > "$FORK_SANDBOX_PERSONAS_DIR/riffler.md" <<'EOF'
---
backend: k8s
---
EOF
bad "backend in persona frontmatter is refused as an unknown key" \
    "frontmatter.backend: unknown key" <<'EOF'
agents:
  riffler: {}
EOF
printf '%s\n' "$saved_riffler_md_for_backend" > "$FORK_SANDBOX_PERSONAS_DIR/riffler.md"

# A codex k8s seat runs as a one-step composed --k8s run, so plain check
# accepts it; check --cluster gates it on FORK_SANDBOX_CLUSTER_CODEX.
cat > "$FORK_SANDBOX_FLEET_FILE" <<'EOF'
agents:
  riffler:
    harness: codex
    backend: k8s
EOF
check "backend k8s seat with harness codex passes plain check" "0" \
    "$("$fleet" check >/dev/null 2>&1; echo $?)"

# tuner.md carries no frontmatter at all, so a bare `backend: k8s` here
# leaves harness unset on both sides -- the resolved value the postmaster
# actually spawns with is claude (harness="${harness:-claude}"), so the
# k8s-backend check must judge it as claude, not as an empty/invalid
# harness.
cat > "$FORK_SANDBOX_FLEET_FILE" <<'EOF'
agents:
  tuner:
    backend: k8s
EOF
check "backend k8s seat with harness unset everywhere defaults to claude and passes" "0" \
    "$("$fleet" check >/dev/null 2>&1; echo $?)"

bad "backend k8s seat with resolved network sealed is refused" \
    "NetworkPolicy's job" <<'EOF'
agents:
  scout:
    harness: pi
    backend: k8s
EOF

bad "backend k8s seat with a preset resolved is refused" \
    "a k8s seat runs a composed pipeline through the 'pipelines' key instead" <<'EOF'
agents:
  riffler:
    backend: k8s
    preset: anything
EOF
k8s_preset_err="$(python3 "$parse" check "$FORK_SANDBOX_FLEET_FILE_DIR/bad.yaml" bad "$FORK_SANDBOX_PERSONAS_DIR" 2>&1)"
case "$k8s_preset_err" in
    *"no composed pipeline"*) no "the k8s preset refusal no longer says 'no composed pipeline'" "$k8s_preset_err" ;;
    *) ok "the k8s preset refusal no longer says 'no composed pipeline'" ;;
esac

cat > "$FORK_SANDBOX_PERSONAS_DIR/lkml.md" <<'EOF'
---
harness: pi
network: sealed
---
EOF
bad "frontmatter-sealed pi seat with backend k8s and no network override is refused" \
    "NetworkPolicy's job" <<'EOF'
agents:
  lkml:
    backend: k8s
EOF
cat > "$FORK_SANDBOX_FLEET_FILE" <<'EOF'
agents:
  lkml:
    backend: k8s
    network: pinned
EOF
check "frontmatter-sealed pi seat with backend k8s passes once network is pinned" "0" \
    "$("$fleet" check >/dev/null 2>&1; echo $?)"
rm -f "$FORK_SANDBOX_PERSONAS_DIR/lkml.md"

printf '%s\n' "$saved_fleet_for_backend" > "$FORK_SANDBOX_FLEET_FILE"

printf '\n== review-target ==\n'

saved_fleet_for_review_target="$(cat "$FORK_SANDBOX_FLEET_FILE")"

cat > "$FORK_SANDBOX_FLEET_FILE" <<'EOF'
agents:
  riffler:
    backend: k8s
    review-target: sets
EOF
check "review-target: sets on a backend k8s seat passes check" "0" \
    "$("$fleet" check >/dev/null 2>&1; echo $?)"
resolve_lines riffler
check "review-target: sets resolves verbatim" "sets" "$r_review_target"

cat > "$FORK_SANDBOX_FLEET_FILE" <<'EOF'
agents:
  riffler:
    backend: k8s
    review-target: follow
EOF
check "review-target: follow on a backend k8s seat passes check" "0" \
    "$("$fleet" check >/dev/null 2>&1; echo $?)"
resolve_lines riffler
check "review-target: follow resolves verbatim" "follow" "$r_review_target"

bad "review-target: bad value is refused" "takes 'sets' or 'follow'" <<'EOF'
agents:
  riffler:
    backend: k8s
    review-target: nonsense
EOF

bad "review-target: two sets seats are refused" \
    "only one seat may carry 'review-target: sets'" <<'EOF'
agents:
  riffler:
    backend: k8s
    review-target: sets
  tuner:
    backend: k8s
    review-target: sets
EOF

cat > "$FORK_SANDBOX_FLEET_FILE" <<'EOF'
agents:
  riffler:
    review-target: follow
  tuner:
    review-target: sets
EOF
check "review-target: follow and sets on local seats pass check" "0" \
    "$("$fleet" check >/dev/null 2>&1; echo $?)"
resolve_lines riffler
check "review-target: a local follow resolves verbatim" "follow" "$r_review_target"

bad "review-target: handler seat cannot carry review-target" \
    "not allowed alongside 'handler: exec'" <<'EOF'
agents:
  riffler:
    handler: exec
    command: some-handler
    review-target: follow
EOF

printf '%s\n' "$saved_fleet_for_review_target" > "$FORK_SANDBOX_FLEET_FILE"

printf '\n== wake-when ==\n'

services_saved_fleet="$(cat "$FORK_SANDBOX_FLEET_FILE")"
cat > "$FORK_SANDBOX_FLEET_FILE" <<'EOF'
agents:
  riffler: {harness: pi, backend: k8s, services: false}
  tuner: {harness: pi, backend: k8s, services: true}
EOF
check "services: booleans pass check" 0 "$("$fleet" check >/dev/null 2>&1; echo $?)"
check "services: false resolves as the 18th line" false "$("$fleet" resolve riffler | sed -n 18p)"
check "services: true resolves as the 18th line" true "$("$fleet" resolve tuner | sed -n 18p)"
bad "services: non-boolean is refused" "agents.riffler.services: must be a YAML boolean" <<'EOF'
agents:
  riffler: {backend: k8s, services: 'false'}
EOF

printf '%s\n' "$services_saved_fleet" > "$FORK_SANDBOX_FLEET_FILE"
saved_fleet_for_wake_when="$(cat "$FORK_SANDBOX_FLEET_FILE")"

cat > "$FORK_SANDBOX_FLEET_FILE" <<'EOF'
agents:
  riffler:
    wake-when: panel-ready.v2
  tuner: {}
EOF
check "wake-when: a valid suffix passes check" "0" \
    "$("$fleet" check >/dev/null 2>&1; echo $?)"
resolve_lines riffler
check "wake-when: resolves verbatim as the 17th line" "panel-ready.v2" "$r_wake_when"
resolve_lines tuner
check "wake-when: empty on a seat that sets none" "" "$r_wake_when"

cat > "$FORK_SANDBOX_FLEET_FILE" <<'EOF'
agents:
  riffler:
    backend: k8s
    review-target: follow
    wake-when: gate
EOF
resolve_lines riffler
check "wake-when: review-target keeps its own line beside it" "follow" "$r_review_target"
check "wake-when: and wake-when keeps its own" "gate" "$r_wake_when"

cat > "$FORK_SANDBOX_FLEET_FILE" <<'EOF'
agents:
  riffler:
    handler: exec
    command: some-handler
    wake-when: gate
EOF
# dump, not check: check also wants the handler's command on disk.
check "wake-when: a handler seat may carry one" "gate" \
    "$(python3 "$parse" dump "$FORK_SANDBOX_FLEET_FILE" fleet.yaml | awk -F'\t' '$3=="wake-when"{print $4}')"

for badval in "Gate" "-gate" ".gate" "a/b" "a b" "gate!" "''"; do
    printf 'agents:\n  riffler:\n    wake-when: %s\n' "$badval" > "$FORK_SANDBOX_FLEET_FILE"
    if "$fleet" check >/dev/null 2>&1; then
        no "wake-when: refuses [$badval]" "check passed"
    else
        ok "wake-when: refuses [$badval]"
    fi
done

bad "wake-when: a non-scalar value is refused" "agents.riffler.wake-when" <<'EOF'
agents:
  riffler:
    wake-when: [a, b]
EOF

saved_riffler_persona="$(cat "$FORK_SANDBOX_PERSONAS_DIR/riffler.md")"
printf '%s\n' "---" "wake-when: gate" "---" "persona" > "$FORK_SANDBOX_PERSONAS_DIR/riffler.md"
bad "wake-when: persona frontmatter refuses it as an unknown key" \
    "frontmatter.wake-when: unknown key" <<'EOF'
agents:
  riffler: {}
EOF
printf '%s\n' "$saved_riffler_persona" > "$FORK_SANDBOX_PERSONAS_DIR/riffler.md"

printf '%s\n' "$saved_fleet_for_wake_when" > "$FORK_SANDBOX_FLEET_FILE"

printf '\n== on-silence ==\n'

saved_fleet_for_on_silence="$(cat "$FORK_SANDBOX_FLEET_FILE")"
cat > "$FORK_SANDBOX_FLEET_FILE" <<'EOF'
agents:
  riffler:
    on-silence: flag
    services: false
  tuner: {}
EOF
check "on-silence: flag passes check" 0 "$("$fleet" check >/dev/null 2>&1; echo $?)"
check "on-silence: resolves as the 19th line" flag "$("$fleet" resolve riffler | sed -n 19p)"
check "on-silence: services keeps the 18th beside it" false "$("$fleet" resolve riffler | sed -n 18p)"
check "on-silence: empty on a seat that sets none" "" "$("$fleet" resolve tuner | sed -n 19p)"
printf '%s\n' 'agents:' '  riffler:' '    on-silence: retry' > "$FORK_SANDBOX_FLEET_FILE.retry"
saved_fleet_retry="$(cat "$FORK_SANDBOX_FLEET_FILE")"
cp "$FORK_SANDBOX_FLEET_FILE.retry" "$FORK_SANDBOX_FLEET_FILE"
rm -f "$FORK_SANDBOX_FLEET_FILE.retry"
check "on-silence: retry passes check" 0 "$("$fleet" check >/dev/null 2>&1; echo $?)"
check "on-silence: retry resolves as the 19th line" retry "$("$fleet" resolve riffler | sed -n 19p)"
printf '%s\n' "$saved_fleet_retry" > "$FORK_SANDBOX_FLEET_FILE"
bad "on-silence: any other value is refused" "agents.riffler.on-silence: takes 'flag' or 'retry', not 'ignore'" <<'EOF'
agents:
  riffler:
    on-silence: ignore
EOF
bad "on-silence: a handler seat may not carry it" "agents.riffler.on-silence: not allowed alongside 'handler: exec'" <<'EOF'
agents:
  riffler:
    handler: exec
    command: some-handler
    on-silence: flag
EOF
saved_riffler_persona="$(cat "$FORK_SANDBOX_PERSONAS_DIR/riffler.md")"
printf '%s\n' "---" "on-silence: flag" "---" "persona" > "$FORK_SANDBOX_PERSONAS_DIR/riffler.md"
bad "on-silence: persona frontmatter refuses it as an unknown key" \
    "frontmatter.on-silence: unknown key" <<'EOF'
agents:
  riffler: {}
EOF
printf '%s\n' "$saved_riffler_persona" > "$FORK_SANDBOX_PERSONAS_DIR/riffler.md"
printf '%s\n' "$saved_fleet_for_on_silence" > "$FORK_SANDBOX_FLEET_FILE"

printf '\n== retry-backoff ==\n'

saved_fleet_for_retry_backoff="$(cat "$FORK_SANDBOX_FLEET_FILE")"
cat > "$FORK_SANDBOX_FLEET_FILE" <<'EOF'
agents:
  riffler:
    retry-backoff: "300,600,1200,1200"
  drummer:
    persona: tuner.md
    retry-backoff: 900
  hooky:
    handler: exec
    command: real-handler
    retry-backoff: "0"
  tuner: {}
EOF
check "retry-backoff: lists, a bare integer and a handler seat pass check" "" \
    "$(FORK_SANDBOX_HANDLERS_DIR="$HANDLERS_TEST_DIR" "$fleet" check 2>&1 >/dev/null)"
check "retry-backoff: a list resolves" 300,600,1200,1200 "$("$fleet" resolve-retry-backoff riffler)"
check "retry-backoff: a bare integer resolves" 900 "$("$fleet" resolve-retry-backoff drummer)"
check "retry-backoff: a handler seat's resolves" 0 "$("$fleet" resolve-retry-backoff hooky)"
check "retry-backoff: unset resolves empty" "" "$("$fleet" resolve-retry-backoff tuner)"
check "retry-backoff: resolve keeps its twenty-three lines" 23 "$("$fleet" resolve riffler | wc -l)"
refuses_rc=0
"$fleet" resolve-retry-backoff no-such-seat >/dev/null 2>&1 || refuses_rc=$?
check "retry-backoff: an unknown agent is refused" 1 "$refuses_rc"
bad "retry-backoff: a trailing comma is refused" "agents.riffler.retry-backoff: expected comma-separated non-negative integers (seconds), not '300,'" <<'EOF'
agents:
  riffler:
    retry-backoff: "300,"
EOF
bad "retry-backoff: a negative entry is refused" "agents.riffler.retry-backoff: expected comma-separated" <<'EOF'
agents:
  riffler:
    retry-backoff: "-5"
EOF
bad "retry-backoff: a list value is refused" "agents.riffler.retry-backoff" <<'EOF'
agents:
  riffler:
    retry-backoff: [300, 600]
EOF
printf '%s\n' "$saved_fleet_for_retry_backoff" > "$FORK_SANDBOX_FLEET_FILE"

printf '\n== on-failure ==\n'

saved_fleet_for_on_failure="$(cat "$FORK_SANDBOX_FLEET_FILE")"
cat > "$FORK_SANDBOX_FLEET_FILE" <<'EOF'
agents:
  riffler:
    on-failure: note
  drummer:
    persona: tuner.md
    on-failure: flag
  hooky:
    handler: exec
    command: real-handler
    on-failure: note
  tuner: {}
EOF
check "on-failure: note and flag pass check, on a handler seat too" "" \
    "$(FORK_SANDBOX_HANDLERS_DIR="$HANDLERS_TEST_DIR" "$fleet" check 2>&1 >/dev/null)"
check "on-failure: note resolves" note "$("$fleet" resolve-on-failure riffler)"
check "on-failure: flag resolves" flag "$("$fleet" resolve-on-failure drummer)"
check "on-failure: a handler seat's note resolves" note "$("$fleet" resolve-on-failure hooky)"
check "on-failure: unset resolves as flag" flag "$("$fleet" resolve-on-failure tuner)"
printf 'A bare persona, no fleet.yaml entry.\n' > "$FORK_SANDBOX_PERSONAS_DIR/soloist.md"
check "on-failure: a bare persona seat resolves as flag" flag "$("$fleet" resolve-on-failure soloist 2>/dev/null || echo refused)"
rm -f -- "$FORK_SANDBOX_PERSONAS_DIR/soloist.md"
check "on-failure: resolve keeps its twenty-three lines" 23 "$("$fleet" resolve riffler | wc -l)"
refuses_rc=0
"$fleet" resolve-on-failure no-such-seat >/dev/null 2>&1 || refuses_rc=$?
check "on-failure: an unknown agent is refused" 1 "$refuses_rc"
bad "on-failure: any other value is refused" "agents.riffler.on-failure: takes 'flag' or 'note', not 'ignore'" <<'EOF'
agents:
  riffler:
    on-failure: ignore
EOF
bad "on-failure: a non-scalar value is refused" "agents.riffler.on-failure" <<'EOF'
agents:
  riffler:
    on-failure: [note]
EOF
saved_riffler_persona="$(cat "$FORK_SANDBOX_PERSONAS_DIR/riffler.md")"
printf '%s\n' "---" "on-failure: note" "---" "persona" > "$FORK_SANDBOX_PERSONAS_DIR/riffler.md"
bad "on-failure: persona frontmatter refuses it as an unknown key" \
    "frontmatter.on-failure: unknown key" <<'EOF'
agents:
  riffler: {}
EOF
printf '%s\n' "$saved_riffler_persona" > "$FORK_SANDBOX_PERSONAS_DIR/riffler.md"
printf '%s\n' "$saved_fleet_for_on_failure" > "$FORK_SANDBOX_FLEET_FILE"

printf '\n== expand ==\n'

check "expand: single agent passes through" "@riffler" "$("$fleet" expand @riffler)"

exp_list="$("$fleet" expand @jam-band)"
check "expand: list expansion preserves members order" "$(printf '@riffler\n@tuner\n@scout')" "$exp_list"

exp_dedup="$("$fleet" expand @riffler,@jam-band)"
check "expand: dedup keeps first-seen position" "$(printf '@riffler\n@tuner\n@scout')" "$exp_dedup"

exp_comma="$("$fleet" expand @tuner,@scout)"
check "expand: comma-separated input" "$(printf '@tuner\n@scout')" "$exp_comma"

exp_spaced="$("$fleet" expand "@tuner, @scout")"
check "expand: comma-space-joined input, mail's canonical To:/Cc: form" \
    "$(printf '@tuner\n@scout')" "$exp_spaced"

refuses "expand: unknown address errors" "$fleet" expand @nobody
refuses "expand: address without @ is rejected" "$fleet" expand riffler

exp_all="$("$fleet" expand @all)"
check "expand: @all yields every fleet.yaml agent, first-seen order" \
    "$(printf '@riffler\n@tuner\n@scout\n@observer\n@loud')" "$exp_all"

exp_all_compose="$("$fleet" expand @riffler,@all)"
check "expand: @all composes inside a longer address list and dedupes" \
    "$(printf '@riffler\n@tuner\n@scout\n@observer\n@loud')" "$exp_all_compose"

# @operator is a real address for routing purposes with zero wake
# candidates behind it: it must succeed (never fall to the
# unknown-address error, see cmd_expand) while contributing no names, so
# a To:/Cc: containing only @operator wakes nobody without ever being
# flagged as an unresolvable typo.
exp_operator_out="$("$fleet" expand @operator)"; exp_operator_rc=$?
check "expand: @operator exits 0" "0" "$exp_operator_rc"
check "expand: @operator prints nothing" "" "$exp_operator_out"
# Byte-exact, because the check above compares through a command
# substitution that strips the trailing newline, so it cannot tell zero
# bytes from a single blank line. "succeeds with zero output" is the
# contract item 47's kickoff tooling keys on: a caller mapfile'ing the
# output must get an empty array, not a one-element array of "".
exp_operator_bytes="$("$fleet" expand @operator | wc -c | tr -d ' ')"
check "expand: @operator emits zero bytes, not a blank line" "0" "$exp_operator_bytes"

exp_all_operator="$("$fleet" expand @all,@operator)"
check "expand: @all,@operator is identical to plain @all" \
    "$exp_all" "$exp_all_operator"

exp_operator_tuner="$("$fleet" expand @operator,@tuner)"
check "expand: @operator,@tuner contributes only @tuner" \
    "@tuner" "$exp_operator_tuner"

printf '\n== roster ==\n'

roster_out="$("$fleet" roster 2>&1)"; roster_rc=$?
check "roster: exits 0 on the fixture" "0" "$roster_rc"
contains "roster: lists riffler" "$roster_out" "riffler"
contains "roster: lists tuner" "$roster_out" "tuner"
contains "roster: lists scout" "$roster_out" "scout"
contains "roster: lists the jam-band list" "$roster_out" "jam-band"

printf '\n== roster includes persona-only agents (no fleet.yaml entry) ==\n'

cat > "$FORK_SANDBOX_PERSONAS_DIR/drifter.md" <<'EOF'
---
harness: codex
---
EOF
roster_loner="$("$fleet" roster 2>&1)"
contains "roster: lists a persona-only agent with no fleet.yaml entry" "$roster_loner" "drifter"
contains "roster: resolves the persona-only agent's harness" "$roster_loner" "harness=codex"
rm -f "$FORK_SANDBOX_PERSONAS_DIR/drifter.md"

printf '\n== members: exactly the names resolve accepts ==\n'

# members is the postmaster's fleet-membership set: it must agree with
# resolve name for name, including a persona-only agent, and leave out a
# list name and an invalid persona file name that resolve would refuse.
cat > "$FORK_SANDBOX_PERSONAS_DIR/drifter.md" <<'EOF2'
---
harness: codex
---
EOF2
: > "$FORK_SANDBOX_PERSONAS_DIR/Not_A_Name.md"
members_out="$("$fleet" members 2>&1)"; members_rc=$?
check "members: exits 0 on the fixture" "0" "$members_rc"
contains "members: lists a fleet.yaml agent" "$members_out" "riffler"
contains "members: lists a persona-only agent" "$members_out" "drifter"
members_agree=1
for m in $members_out; do
    "$fleet" resolve "$m" >/dev/null 2>&1 || { members_agree=0; printf '  resolve refuses member %s\n' "$m"; }
done
check "members: resolve accepts every listed name" "1" "$members_agree"
members_extra=""
for m in jam-band Not_A_Name nobody-here; do
    if "$fleet" resolve "$m" >/dev/null 2>&1; then
        grep -qx -- "$m" <<< "$members_out" || members_extra+="$m "
    else
        ! grep -qx -- "$m" <<< "$members_out" || members_extra+="$m "
    fi
done
check "members: a name resolve refuses is absent, one it accepts is present" "" "$members_extra"
check "members: one name per line, sorted, no duplicates" \
    "$(LC_ALL=C sort -u <<< "$members_out")" "$members_out"
rm -f "$FORK_SANDBOX_PERSONAS_DIR/drifter.md" "$FORK_SANDBOX_PERSONAS_DIR/Not_A_Name.md"

printf '\n== roster shows wake-on-cc on a handler seat ==\n'

# wake-on-cc is NOT in LLM_ONLY_FIELDS -- a handler seat can set it, and it
# genuinely governs whether that handler wakes on a Cc (see
# fork-sandbox-postmaster.sh's pm_wake_via / wake-on-cc handling). roster's
# handler-seat line must surface it rather than silently drop it the way it
# drops the fields that really are always empty for a handler.
saved_fleet_for_handler="$(cat "$FORK_SANDBOX_FLEET_FILE")"
cat > "$FORK_SANDBOX_FLEET_FILE" <<'EOF'
agents:
  riffler:
    model: sonnet
  quietbot:
    handler: exec
    command: some-handler
    wake-on-cc: false
EOF
roster_handler="$("$fleet" roster 2>&1)"
contains "roster: lists the handler seat" "$roster_handler" "quietbot"
contains "roster: handler seat line names the command" "$roster_handler" "command=some-handler"
contains "roster: handler seat line surfaces wake-on-cc=false" "$roster_handler" "wake-on-cc=false"
printf '%s\n' "$saved_fleet_for_handler" > "$FORK_SANDBOX_FLEET_FILE"

printf '\n== missing fleet file / personas dir ==\n'

new_root MISSING_DIR
missing_fleet="$MISSING_DIR/no-such-fleet.yaml"
missing_personas="$MISSING_DIR/no-such-personas"

saved_fleet="$FORK_SANDBOX_FLEET_FILE"
export FORK_SANDBOX_FLEET_FILE="$missing_fleet"
refuses "check: missing fleet file is refused" "$fleet" check
refuses "roster: missing fleet file is refused" "$fleet" roster
check "check: missing fleet file message names it" "1" \
    "$("$fleet" check 2>&1 | grep -c "no fleet file")"
export FORK_SANDBOX_FLEET_FILE="$saved_fleet"

saved_personas="$FORK_SANDBOX_PERSONAS_DIR"
export FORK_SANDBOX_PERSONAS_DIR="$missing_personas"
refuses "check: missing personas dir is refused" "$fleet" check
check "check: missing personas dir message names it" "1" \
    "$("$fleet" check 2>&1 | grep -c "no personas dir")"
export FORK_SANDBOX_PERSONAS_DIR="$saved_personas"

printf '\n== personas alone, no fleet file (a valid fleet of unlisted agents) ==\n'

new_root LONER_PERSONAS_DIR
export FORK_SANDBOX_PERSONAS_DIR="$LONER_PERSONAS_DIR"
cat > "$LONER_PERSONAS_DIR/loner.md" <<'EOF'
---
harness: codex
---
EOF
saved_fleet="$FORK_SANDBOX_FLEET_FILE"
export FORK_SANDBOX_FLEET_FILE="$MISSING_DIR/still-no-fleet.yaml"
resolve_lines loner
check "expand/resolve: bare agent works from persona alone, no fleet file" "codex" "$r_harness"
check "expand: bare agent from persona alone" "@loner" "$("$fleet" expand @loner)"
check "expand: @all with no fleet file expands to bare personas alone" \
    "@loner" "$("$fleet" expand @all)"
export FORK_SANDBOX_FLEET_FILE="$saved_fleet"
export FORK_SANDBOX_PERSONAS_DIR="$saved_personas"

printf '\n== pi-local is rejected as a harness value ==\n'

bad "pi-local names the two-axis spelling instead" "harness: pi" "network: sealed" <<'EOF'
agents:
  legacy:
    harness: pi-local
EOF

printf '\n== teardown ==\n'

# Asserts path $2 does/does not exist, per $1 ("gone" or "present").
path_state() {
    local label="$1" want="$2" path="$3"
    if [[ "$want" == gone ]]; then
        if [[ -e "$path" ]]; then no "$label" "still present: $path"; else ok "$label"; fi
    else
        if [[ -e "$path" ]]; then ok "$label"; else no "$label" "missing: $path"; fi
    fi
}

new_root FORK_SANDBOX_MAIL_ROOT
export FORK_SANDBOX_MAIL_ROOT
PM_STATE="$FORK_SANDBOX_MAIL_ROOT/.postmaster"

# alice/th1: a full seat -- workspace, session record, session state.
mkdir -p -- "$PM_STATE/workspaces/th1/alice" "$PM_STATE/state/th1/alice" "$PM_STATE/sessions/th1"
echo sid-alice > "$PM_STATE/sessions/th1/alice"
mkdir -p -- "$PM_STATE/sessions/th1/.targets"
echo 0123456789abcdef0123456789abcdef01234567 > "$PM_STATE/sessions/th1/.targets/alice"
echo 0123456789abcdef0123456789abcdef01234567 > "$PM_STATE/sessions/th1/.targets/zed"

td_out="$("$fleet" teardown alice --thread th1)"; td_rc=$?
check "teardown: no-live-run seat exits 0" "0" "$td_rc"
contains "teardown: reports workspace removed" "$td_out" "workspace"
contains "teardown: reports session record removed" "$td_out" "session record"
contains "teardown: reports session state removed" "$td_out" "session state"
path_state "teardown: workspace actually removed" gone "$PM_STATE/workspaces/th1/alice"
path_state "teardown: session record actually removed" gone "$PM_STATE/sessions/th1/alice"
path_state "teardown: session state actually removed" gone "$PM_STATE/state/th1/alice"
path_state "teardown: the session's review-target label removed" gone "$PM_STATE/sessions/th1/.targets/alice"
path_state "teardown: another seat's review-target label untouched" present "$PM_STATE/sessions/th1/.targets/zed"

td_out2="$("$fleet" teardown alice --thread th1)"; td_rc2=$?
check "teardown: nothing-to-remove exits 0" "0" "$td_rc2"
contains "teardown: nothing-to-remove message" "$td_out2" "nothing to remove"

# bob/th2: a live, not-yet-harvested run -- teardown must refuse it.
mkdir -p -- "$PM_STATE/workspaces/th2/bob" "$PM_STATE/runs" "$PM_STATE/harvested"
printf 'AGENT=bob\nTHREAD=th2\n' > "$PM_STATE/runs/run-bob.env"
td_out3="$("$fleet" teardown bob --thread th2 2>&1)"; td_rc3=$?
check "teardown: live-run refusal exits 1" "1" "$td_rc3"
contains "teardown: live-run refusal names the run" "$td_out3" "run-bob"
path_state "teardown: live-run seat's workspace untouched" present "$PM_STATE/workspaces/th2/bob"

# carol has seats on two threads; teardown with no --thread sweeps both.
mkdir -p -- "$PM_STATE/workspaces/th3/carol" "$PM_STATE/workspaces/th4/carol"
td_out4="$("$fleet" teardown carol)"; td_rc4=$?
check "teardown: bare agent (no --thread) sweeps every thread, exits 0" "0" "$td_rc4"
contains "teardown: bare agent tears down th3" "$td_out4" "carol/th3"
contains "teardown: bare agent tears down th4" "$td_out4" "carol/th4"
path_state "teardown: th3 workspace actually gone" gone "$PM_STATE/workspaces/th3/carol"
path_state "teardown: th4 workspace actually gone" gone "$PM_STATE/workspaces/th4/carol"

# --all: a mix of a clean seat and bob's still-live one -- best-effort,
# both outcomes reported, non-zero exit because one seat was refused.
mkdir -p -- "$PM_STATE/workspaces/th5/dave"
td_out5="$("$fleet" teardown --all 2>&1)"; td_rc5=$?
check "teardown --all: exits 1 when any seat is refused" "1" "$td_rc5"
contains "teardown --all: reports the refused seat" "$td_out5" "run-bob"
contains "teardown --all: reports the cleanly torn down seat" "$td_out5" "dave/th5"
path_state "teardown --all: dave workspace actually gone" gone "$PM_STATE/workspaces/th5/dave"
path_state "teardown --all: bob (live) workspace untouched" present "$PM_STATE/workspaces/th2/bob"

# Once bob's run is no longer live, --all clears the rest and settles at
# "nothing to tear down" -- still exit 0, not an error.
rm -f -- "$PM_STATE/runs/run-bob.env"
"$fleet" teardown --all >/dev/null; td_rc6=$?
check "teardown --all: clean sweep once the run clears exits 0" "0" "$td_rc6"

td_out7="$("$fleet" teardown --all)"; td_rc7=$?
check "teardown --all: nothing left exits 0" "0" "$td_rc7"
contains "teardown --all: nothing-to-tear-down message" "$td_out7" "nothing to tear down"

# --thread is a path component, exactly like <agent>: a traversal value must
# not be able to steer the removal outside the state tree.
refuses "teardown: --thread with a '/' is refused" \
    "$fleet" teardown alice --thread "../escape"
refuses "teardown: --thread of '..' is refused" \
    "$fleet" teardown alice --thread ".."
refuses "teardown: --thread of '.' is refused" \
    "$fleet" teardown alice --thread "."

# eve/th6: the workspace's own git-dir lock is the authoritative liveness
# signal, checked in ADDITION to runs/*.env -- a workspace can be mid-clone
# for a wake the postmaster has not finished recording yet (no runs/*.env
# exists), and teardown must still refuse it rather than pull the clone out
# from under that in-flight run. Simulated by holding the same lock
# fork-sandbox-lib.sh's fs_lock_clone_dir takes, with no runs/*.env at all.
mkdir -p -- "$PM_STATE/workspaces/th6/eve/.git"
(
    exec {eve_lock_fd}<>"$PM_STATE/workspaces/th6/eve/.git/fork-sandbox-lock"
    flock "$eve_lock_fd"
    touch "$work/eve-lock-held"
    sleep 30
) &
eve_holder_pid=$!
for _ in $(seq 1 50); do
    [[ -e "$work/eve-lock-held" ]] && break
    sleep 0.1
done

td_out8="$("$fleet" teardown eve --thread th6 2>&1)"; td_rc8=$?
pkill -TERM -P "$eve_holder_pid" 2>/dev/null
kill "$eve_holder_pid" 2>/dev/null
wait "$eve_holder_pid" 2>/dev/null
rm -f -- "$work/eve-lock-held"

check "teardown: a workspace locked with no runs/*.env yet is refused" "1" "$td_rc8"
contains "teardown: names the workspace lock as the reason" "$td_out8" "locked"
path_state "teardown: locked-workspace seat untouched" present "$PM_STATE/workspaces/th6/eve"

# Once the lock is released, the same seat tears down normally.
"$fleet" teardown eve --thread th6 >/dev/null; td_rc9=$?
check "teardown: the same seat tears down once the lock clears" "0" "$td_rc9"
path_state "teardown: eve workspace gone once unlocked" gone "$PM_STATE/workspaces/th6/eve"

# A mid-flight routing pass holds the postmaster's own lock; teardown must
# not run against it (a sweep started under it could tear down a seat the
# router is about to spawn a wake for).
mkdir -p -- "$PM_STATE/workspaces/th7/frank"
(
    exec {pm_lock_fd}<>"$PM_STATE/lock"
    flock "$pm_lock_fd"
    touch "$work/pm-lock-held"
    sleep 30
) &
pm_holder_pid=$!
for _ in $(seq 1 50); do
    [[ -e "$work/pm-lock-held" ]] && break
    sleep 0.1
done

td_out10="$("$fleet" teardown frank --thread th7 2>&1)"; td_rc10=$?
pkill -TERM -P "$pm_holder_pid" 2>/dev/null
kill "$pm_holder_pid" 2>/dev/null
wait "$pm_holder_pid" 2>/dev/null
rm -f -- "$work/pm-lock-held"

check "teardown: refuses while the postmaster's own lock is held" "1" "$td_rc10"
contains "teardown: names the postmaster lock as the reason" "$td_out10" "lock"
path_state "teardown: seat untouched while the postmaster lock is held" \
    present "$PM_STATE/workspaces/th7/frank"

"$fleet" teardown frank --thread th7 >/dev/null; td_rc11=$?
check "teardown: the same seat tears down once the postmaster lock clears" "0" "$td_rc11"
path_state "teardown: frank workspace gone once the postmaster lock clears" \
    gone "$PM_STATE/workspaces/th7/frank"

unset FORK_SANDBOX_MAIL_ROOT

printf '\n== check --cluster ==\n'

# Each fleet is built in its own throwaway dirs and checked with the env
# passed inline, so nothing here leaks into the sections around it.
cl_dir="" cl_out="" cl_rc=0
cl_fleet() {
    # fleet.yaml body on stdin; leaves the dirs under $cl_dir.
    new_root cl_dir
    mkdir -p -- "$cl_dir/personas" "$cl_dir/presets" "$cl_dir/handlers"
    cat > "$cl_dir/fleet.yaml"
    printf 'Standing instructions.\n' > "$cl_dir/personas/alpha.md"
    printf 'Standing instructions.\n' > "$cl_dir/personas/beta.md"
    printf '#!/bin/sh\nexit 0\n' > "$cl_dir/handlers/echo-handler"
    chmod +x -- "$cl_dir/handlers/echo-handler"
    cat > "$cl_dir/presets/all-pi.yaml" <<'YAML'
agents:
  coder: {harness: pi, model: small}
pipeline:
  - action: code
    agent: coder
YAML
    cat > "$cl_dir/presets/has-codex.yaml" <<'YAML'
agents:
  coder: {harness: pi, model: small}
  reviewer: {harness: codex, model: gpt-5}
pipeline:
  - action: code
    agent: coder
  - action: review
    agent: reviewer
    repeat: 2
YAML
    cat > "$cl_dir/presets/has-claude.yaml" <<'YAML'
agents:
  coder: {harness: pi, model: small}
  reviewer: {harness: claude, model: opus}
pipeline:
  - action: code
    agent: coder
  - action: review
    agent: reviewer
    repeat: 2
YAML
}
cl_run() {
    # $1 = "--cluster" or "" (plain check); $2 = "1" to set
    # FORK_SANDBOX_CLUSTER_CLAUDE=1, else unset; $3 the same for
    # FORK_SANDBOX_CLUSTER_CODEX. Sets cl_out and cl_rc. Not
    # run in a command substitution, or cl_rc would be lost with the
    # subshell.
    cl_out="$(FORK_SANDBOX_FLEET_FILE="$cl_dir/fleet.yaml" \
        FORK_SANDBOX_PERSONAS_DIR="$cl_dir/personas" \
        FORK_SANDBOX_PRESETS_DIR="$cl_dir/presets" \
        FORK_SANDBOX_HANDLERS_DIR="$cl_dir/handlers" \
        FORK_SANDBOX_CLUSTER_CLAUDE="${2:-}" \
        FORK_SANDBOX_CLUSTER_CODEX="${3:-}" \
        "$fleet" check ${1:+"$1"} 2>&1)"
    cl_rc=$?
}
lacks() {
    local label="$1" haystack="$2" needle="$3"
    case "$haystack" in
        *"$needle"*) no "$label" "'$needle' unexpectedly found in: $haystack" ;;
        *) ok "$label" ;;
    esac
}

cl_fleet <<'EOF'
agents:
  alpha: {harness: pi, backend: k8s}
  beta: {harness: pi, backend: k8s}
  notifier: {handler: exec, command: echo-handler}
lists:
  all-hands: {members: [alpha, beta, notifier]}
EOF
cl_fleet <<'EOF'
agents:
  alpha: {harness: pi, backend: k8s, services: false}
  beta: {harness: pi, backend: k8s, services: true}
EOF
cl_run --cluster
check "cluster: services booleans pass" 0 "$cl_rc"

cl_run --cluster
check "cluster: an all-pi k8s fleet with a handler seat passes" "0" "$cl_rc"
check "cluster: ... and prints nothing" "" "$cl_out"
cl_run ""
check "cluster: the same fleet passes plain check" "0" "$cl_rc"

cl_fleet <<'EOF'
agents:
  alpha: {harness: pi, backend: k8s}
  beta: {harness: pi}
EOF
cl_run --cluster
check "cluster: a local seat is refused" "1" "$cl_rc"
contains "cluster: the local-seat error names the agent" "$cl_out" "agents.beta"
contains "cluster: the local-seat error gives the reason" "$cl_out" \
    "a cluster postmaster cannot run local seats (they need bwrap)"
lacks "cluster: the k8s seat is not named" "$cl_out" "agents.alpha"
cl_run ""
check "cluster: the same local-seat fleet passes plain check" "0" "$cl_rc"

cl_fleet <<'EOF'
agents:
  alpha: {harness: pi, backend: local}
EOF
cl_run --cluster
check "cluster: an explicit backend: local seat is refused" "1" "$cl_rc"

cl_fleet <<'EOF'
triage: {}
agents:
  alpha: {harness: pi, backend: k8s}
EOF
cl_run --cluster
check "cluster: a top-level triage block is refused" "1" "$cl_rc"
contains "cluster: the triage error says why" "$cl_out" "the triage classifier runs in a local sandbox"
cl_run ""
check "cluster: the same triage fleet passes plain check" "0" "$cl_rc"

cl_fleet <<'EOF'
agents:
  alpha: {harness: pi, backend: k8s}
  beta: {harness: claude, backend: k8s}
EOF
cl_run --cluster
check "cluster: a claude seat is refused without the credential var" "1" "$cl_rc"
contains "cluster: the harness error names the agent" "$cl_out" "agents.beta.harness"
contains "cluster: the harness error names the k8s.env key" "$cl_out" \
    "K8S_POSTMASTER_CLAUDE_CREDENTIALS_FILE"
cl_run "" ""
check "cluster: the same claude fleet passes plain check" "0" "$cl_rc"
cl_run --cluster 1
check "cluster: a claude seat is accepted with the credential var" "0" "$cl_rc"
check "cluster: ... and prints nothing" "" "$cl_out"

cl_fleet <<'EOF'
agents:
  alpha: {backend: k8s}
EOF
cl_run --cluster
check "cluster: a seat with no harness anywhere (claude by default) is refused" "1" "$cl_rc"

# A codex seat mirrors the claude gate: refused until install --postmaster
# has given the container a managed codex login (FORK_SANDBOX_CLUSTER_CODEX=1),
# and the claude gate alone does not let it through.
cl_fleet <<'EOF'
agents:
  alpha: {harness: pi, backend: k8s}
  beta: {harness: codex, model: gpt-9.9-fixture, backend: k8s}
EOF
cl_run --cluster
check "cluster: a codex seat is refused without the codex var" "1" "$cl_rc"
contains "cluster: the codex harness error names the agent" "$cl_out" "agents.beta.harness"
contains "cluster: the codex harness error names the k8s.env key" "$cl_out" \
    "K8S_POSTMASTER_CODEX_SECRET"
cl_run --cluster 1
check "cluster: the claude var alone does not admit a codex seat" "1" "$cl_rc"
cl_run "" ""
check "cluster: the same codex fleet passes plain check" "0" "$cl_rc"
cl_run --cluster "" 1
check "cluster: a codex seat is accepted with the codex var" "0" "$cl_rc"
check "cluster: ... and prints nothing" "" "$cl_out"
cl_fleet <<'EOF'
agents:
  beta: {harness: claude, backend: k8s}
EOF
cl_run --cluster "" 1
check "cluster: the codex var alone does not admit a claude seat" "1" "$cl_rc"

cl_fleet <<'EOF'
agents:
  alpha: {harness: pi, preset: has-codex}
EOF
cl_run --cluster
check "cluster: a preset naming a codex agent is refused" "1" "$cl_rc"
contains "cluster: the preset error names the seat, preset and agent" "$cl_out" \
    "agents.alpha.preset: preset 'has-codex' agent 'reviewer' uses harness 'codex'"
cl_run "" ""
check "cluster: the same preset fleet passes plain check" "0" "$cl_rc"
cl_run --cluster 1
check "cluster: a codex preset leg is refused even with the credential var" "1" "$cl_rc"
contains "cluster: the codex preset error names the codex key" "$cl_out" \
    "K8S_POSTMASTER_CODEX_SECRET"
cl_run --cluster "" 1
lacks "cluster: a preset naming a codex agent adds no preset error with the codex var" \
    "$cl_out" "agents.alpha.preset"

cl_fleet <<'EOF'
agents:
  alpha: {harness: pi, preset: has-claude}
EOF
cl_run --cluster
check "cluster: a preset naming a claude agent is refused without the credential var" "1" "$cl_rc"
contains "cluster: the claude-preset error names the seat, preset and agent" "$cl_out" \
    "agents.alpha.preset: preset 'has-claude' agent 'reviewer' uses harness 'claude'"
cl_run --cluster 1
# backend: k8s is deliberately left off this fleet, same as the has-codex
# fixture above: a preset seat on backend k8s is refused outright for an
# unrelated reason (fork-sandbox-fleet-parse.py: a k8s seat runs a composed
# pipeline through `pipelines` instead), so rc can't be 0 here either way. This
# isolates the claude-preset-leg check itself: with the var set, its error
# no longer appears.
lacks "cluster: a preset naming a claude agent adds no preset error with the credential var" \
    "$cl_out" "agents.alpha.preset"

cl_fleet <<'EOF'
agents:
  alpha: {harness: pi, preset: all-pi}
EOF
cl_run --cluster
lacks "cluster: a pi-only preset adds no preset error" "$cl_out" "agents.alpha.preset"

# A claude seat whose model is a full Claude id would get a 200k window on
# the cluster, and submit refuses it, so check --cluster flags it first,
# naming the alias; an alias, an id ending in [1m], haiku, a non-Anthropic id
# and a non-claude seat pass. Plain check is unchanged.
cl_fleet <<'EOF'
agents:
  alpha: {harness: claude, model: claude-opus-5-5, backend: k8s}
  beta: {harness: claude, model: opus, backend: k8s}
  gamma: {harness: claude, model: "claude-sonnet-5-5[1m]", backend: k8s}
  delta: {harness: claude, model: haiku, backend: k8s}
  eps: {harness: claude, model: Qwen/Qwen3-8B, backend: k8s}
  zeta: {harness: pi, model: claude-fable-5-2, backend: k8s}
EOF
for cl_p in gamma delta eps zeta; do
    printf 'Standing instructions.\n' > "$cl_dir/personas/$cl_p.md"
done
cl_run --cluster 1
check "cluster: a claude seat with a full Claude id is refused" "1" "$cl_rc"
contains "cluster: the full-id error names the seat" "$cl_out" \
    "agents.alpha.model: harness claude: model 'claude-opus-5-5' is a full Claude model id"
contains "cluster: the full-id error names the alias to use" "$cl_out" "use 'opus' instead"
check "cluster: only that seat is flagged" "1" "$(grep -c 'full Claude model id' <<< "$cl_out")"
cl_run "" ""
check "cluster: the same full-id fleet passes plain check" "0" "$cl_rc"
cat > "$cl_dir/presets/claude-full-id.yaml" <<'YAML'
agents:
  coder: {harness: claude, model: sonnet}
  reviewer: {harness: claude, model: claude-fable-5-2}
pipeline:
  - action: code
    agent: coder
  - action: review
    agent: reviewer
    repeat: 2
YAML
cat > "$cl_dir/fleet.yaml" <<'EOF'
agents:
  alpha: {harness: pi, preset: claude-full-id}
EOF
cl_run --cluster 1
contains "cluster: a preset claude agent with a full Claude id is flagged" "$cl_out" \
    "agents.alpha.preset: preset 'claude-full-id' agent 'reviewer': harness claude: model 'claude-fable-5-2' is a full Claude model id"
contains "cluster: ... and the preset error names fable" "$cl_out" "use 'fable' instead"
lacks "cluster: the preset's alias agent is not flagged" "$cl_out" "agent 'coder'"

# A claude preset agent whose claude-args set the model would override its
# seat's model on the cluster, and submit refuses it, so check --cluster
# flags it too, in either spelling; other claude-args pass.
cat > "$cl_dir/presets/claude-args-model.yaml" <<'YAML'
agents:
  coder: {harness: claude, model: opus, claude-args: --effort high}
  reviewer: {harness: claude, model: opus, claude-args: --effort high --model claude-opus-5-5}
  checker: {harness: claude, model: sonnet, claude-args: --model=sonnet}
pipeline:
  - action: code
    agent: coder
  - action: review
    agent: reviewer
    repeat: 1
  - action: review
    agent: checker
    repeat: 1
YAML
cat > "$cl_dir/fleet.yaml" <<'EOF'
agents:
  alpha: {harness: pi, preset: claude-args-model}
EOF
cl_run --cluster 1
check "cluster: a preset whose claude-args set the model is refused" "1" "$cl_rc"
contains "cluster: a --model VALUE in a preset agent's claude-args is flagged" "$cl_out" \
    "agents.alpha.preset: preset 'claude-args-model' agent 'reviewer': its claude-args set the model ('--model claude-opus-5-5')"
contains "cluster: a --model=VALUE in a preset agent's claude-args is flagged" "$cl_out" \
    "agent 'checker': its claude-args set the model ('--model=sonnet')"
lacks "cluster: claude-args without a model flag are not flagged" "$cl_out" "agent 'coder'"
cl_run "" ""
check "cluster: the same claude-args preset passes plain check" "0" "$cl_rc"

# A pipelines seat is checked row by row, like a preset per row: the spec
# names its harnesses, and the seat's own (empty) harness line never runs.
cl_fleet <<'EOF'
agents:
  alpha: {backend: k8s, pipelines: {default: copus1-ropus1, xs: csonnet1-rsol1}}
  beta: {harness: pi, backend: k8s}
EOF
cl_run --cluster 1
check "cluster: a pipelines row seating codex is refused without its credential" "1" "$cl_rc"
contains "cluster: the pipelines-row error names the row and the agent" "$cl_out" \
    "agents.alpha.pipelines.xs: preset 'csonnet1-rsol1' agent"
lacks "cluster: the claude-only default row adds no error with the claude credential" \
    "$cl_out" "agents.alpha.pipelines.default"
cl_run --cluster 1 1
check "cluster: every pipelines row passes once each harness is credentialed" "0" "$cl_rc"
# fleet.yaml `thinking` beside pipelines (the effort of every code and plan
# segment) passes the cluster check too.
cl_fleet <<'EOF'
agents:
  alpha: {backend: k8s, thinking: xhigh, pipelines: {default: copus1-rastra1-ropus1-mopus1}}
  beta: {harness: pi, backend: k8s}
EOF
cl_run --cluster 1 1
check "cluster: a pipelines seat with thinking passes" "0" "$cl_rc"
[[ "$cl_rc" == 0 ]] || printf '        %s\n' "$cl_out"

# A preset name with no file that parses as a --pipeline spec must get the
# same cluster harness-compatibility check a preset file gets -- before
# fleet_resolve_preset_yaml, `-f $PRESETS_DIR/$preset.yaml` was false for a
# spec, so check_cluster's `[[ ... ]] || continue` silently skipped it,
# letting a codex-harness spec through a cluster check clean.
cl_fleet <<'EOF'
agents:
  alpha: {harness: pi, preset: rsol}
EOF
cl_run --cluster
check "cluster: a --pipeline spec naming a codex agent is refused" "1" "$cl_rc"
contains "cluster: the spec-preset error names the seat, preset and agent" "$cl_out" \
    "agents.alpha.preset: preset 'rsol' agent 'reviewer' uses harness 'codex'"
cl_run "" ""
check "cluster: the same spec-preset fleet passes plain check" "0" "$cl_rc"
cl_run --cluster 1
check "cluster: a codex spec-preset leg is refused even with the credential var" "1" "$cl_rc"
cl_run --cluster "" 1
lacks "cluster: a codex spec-preset adds no preset error with the codex var" \
    "$cl_out" "agents.alpha.preset"

cl_fleet <<'EOF'
agents:
  alpha: {harness: pi, preset: ropus}
EOF
cl_run --cluster
check "cluster: a --pipeline spec naming a claude agent is refused without the credential var" \
    "1" "$cl_rc"
contains "cluster: the claude-spec-preset error names the seat, preset and agent" "$cl_out" \
    "agents.alpha.preset: preset 'ropus' agent 'reviewer' uses harness 'claude'"
cl_run --cluster 1
lacks "cluster: a claude spec-preset adds no preset error with the credential var" \
    "$cl_out" "agents.alpha.preset"

cl_fleet <<'EOF'
agents:
  alpha: {harness: claude}
  beta: {harness: pi}
triage: {}
EOF
cl_run --cluster
check "cluster: every problem is reported, not just the first" "4" \
    "$(printf '%s\n' "$cl_out" | grep -c '^Error:')"

printf '\n== pipelines ==\n'

# A composed seat's persona carries no frontmatter (the spec names its
# harness and model); the brief and finalize files are not .md, or each
# would also make a bare-persona agent of its own.
pl_personas="$FORK_SANDBOX_PERSONAS_DIR"
printf 'Strums.\n' > "$pl_personas/strummer.md"
printf 'Look hard at the bridge.\n' > "$pl_personas/strummer-brief.txt"
printf '#!/bin/sh\nexit 0\n' > "$pl_personas/strummer-finalize.sh"
printf -- '---\nharness: claude\nmodel: opus\nthinking: high\npreset: x\nnetwork: pinned\ndescription: Strums for all.\n---\nStrums.\n' \
    > "$pl_personas/strum-all.md"
# strum-all.md is also a bare-persona agent of its own, whose preset
# `check` requires to exist.
pl_saved_presets="${FORK_SANDBOX_PRESETS_DIR-}"
export FORK_SANDBOX_PRESETS_DIR="$work/pl-presets"
mkdir -p "$FORK_SANDBOX_PRESETS_DIR"
: > "$FORK_SANDBOX_PRESETS_DIR/x.yaml"
pl_fleet="$FORK_SANDBOX_FLEET_FILE_DIR/pipelines.yaml"
pl_saved_fleet="$FORK_SANDBOX_FLEET_FILE"
export FORK_SANDBOX_FLEET_FILE="$pl_fleet"

cat > "$pl_fleet" <<'EOF'
agents:
  strummer:
    pipelines: {default: copus1-ropus1, xs: csonnet1-ropus1, l: pfable1-copus1-ropus3}
    review-brief: strummer-brief.txt
    finalize: strummer-finalize.sh
EOF
pl_err="$("$fleet" check 2>&1)"; pl_rc=$?
check "pipelines: a valid local seat passes check" "0" "$pl_rc"
[[ "$pl_rc" == 0 ]] || printf '        %s\n' "$pl_err"
resolve_lines strummer
check "pipelines: resolve line 21 is the table, key=spec in file order" \
    "default=copus1-ropus1 xs=csonnet1-ropus1 l=pfable1-copus1-ropus3" "$r_pipelines"
check "pipelines: resolve line 22 is the review brief's path" \
    "$pl_personas/strummer-brief.txt" "$r_review_brief"
check "pipelines: resolve line 23 is the finalize script's path" \
    "$pl_personas/strummer-finalize.sh" "$r_finalize"
check "pipelines: resolve still prints twenty-three lines" "23" \
    "$("$fleet" resolve strummer | wc -l)"
check "pipelines: dump carries 25 field lines per agent" "25" \
    "$(python3 "$parse" dump "$pl_fleet" x | grep -c $'^agent\tstrummer\t')"

cat > "$pl_fleet" <<'EOF'
agents:
  strummer:
    backend: k8s
    pipelines: {default: copus1-ropus1}
EOF
check "pipelines: a valid k8s seat passes check" "0" \
    "$("$fleet" check >/dev/null 2>&1; echo $?)"

# A shared persona's harness/model/thinking/preset defaults are ignored,
# not refused, for a composed seat -- on both backends (a k8s seat would
# otherwise also trip the preset refusal) -- while its other frontmatter
# fields still resolve. Without `pipelines:` the same persona still
# supplies all four.
for pl_backend in local k8s; do
    cat > "$pl_fleet" <<EOF
agents:
  strummer:
    persona: strum-all.md
    backend: $pl_backend
    pipelines: {default: copus1-ropus1}
EOF
    pl_err="$("$fleet" check 2>&1)"; pl_rc=$?
    check "pipelines ($pl_backend): frontmatter harness/model/thinking/preset pass check" \
        "0" "$pl_rc"
    [[ "$pl_rc" == 0 ]] || printf '        %s\n' "$pl_err"
    resolve_lines strummer
    check "pipelines ($pl_backend): resolve drops the frontmatter's four" "||||" \
        "$r_harness|$r_model|$r_thinking|$r_preset|"
    check "pipelines ($pl_backend): other frontmatter fields still resolve" \
        "pinned|Strums for all." "$r_network|$r_description"
done
# fleet.yaml `thinking` IS allowed beside pipelines: the --effort of every
# code and plan segment. resolve prints it on the thinking line; the
# persona's own thinking stays ignored, so a shared default never sets it.
for pl_backend in local k8s; do
    cat > "$pl_fleet" <<EOF
agents:
  strummer:
    persona: strum-all.md
    backend: $pl_backend
    thinking: xhigh
    pipelines: {default: copus1-rastra1, l: copus1-rastra1-ropus1-mopus1, p: pfable1-copus1-ropus1}
EOF
    pl_err="$("$fleet" check 2>&1)"; pl_rc=$?
    check "pipelines ($pl_backend): fleet.yaml thinking beside pipelines passes check" \
        "0" "$pl_rc"
    [[ "$pl_rc" == 0 ]] || printf '        %s\n' "$pl_err"
    resolve_lines strummer
    check "pipelines ($pl_backend): resolve prints fleet.yaml's thinking, not the persona's" \
        "|xhigh||" "$r_harness|$r_thinking|$r_model|$r_preset"
done
bad "pipelines: thinking outside the effort vocabulary is refused" \
    "agents.strummer.thinking: beside 'pipelines' this is the --effort level of every code and plan segment" <<'EOF'
agents:
  strummer:
    thinking: huge
    pipelines: {default: copus1-ropus1}
EOF
for pl_row in csol1-ropus1 copus1-cluna1-ropus1; do
    pl_seg="step 1 (code, agent 'coder') runs on codex"
    [[ "$pl_row" == copus1-* ]] && pl_seg="step 2 (code, agent 'coder2') runs on codex"
    bad "pipelines: thinking beside a row coding on a harness with no effort ($pl_row) is refused" \
        "agents.strummer.pipelines.xs: '$pl_row' $pl_seg" "agents.strummer.thinking" <<EOF
agents:
  strummer:
    thinking: high
    pipelines: {default: copus1-ropus1, xs: $pl_row}
EOF
done
cat > "$pl_fleet" <<'EOF'
agents:
  strummer:
    pipelines: {default: copus1-ropus1, xs: csol1-ropus1}
EOF
check "pipelines: a codex code row passes check without thinking" "0" \
    "$("$fleet" check >/dev/null 2>&1; echo $?)"
cat > "$pl_fleet" <<'EOF'
agents:
  strummer:
    persona: strum-all.md
EOF
resolve_lines strummer
check "pipelines: without pipelines the frontmatter's four still resolve" \
    "claude|opus|high|x" "$r_harness|$r_model|$r_thinking|$r_preset"
export FORK_SANDBOX_FLEET_FILE="$pl_saved_fleet"

bad "pipelines: no default row is refused" "agents.strummer.pipelines.default: required" <<'EOF'
agents:
  strummer:
    pipelines: {xs: csonnet1-ropus1}
EOF
for pl_key in Xs 1x abcdefghijklmnopq; do
    bad "pipelines: size key '$pl_key' is refused" "size keys match" \
        "agents.strummer.pipelines.$pl_key" <<EOF
agents:
  strummer:
    pipelines: {default: copus1-ropus1, $pl_key: csonnet1-ropus1}
EOF
done
for pl_spec in cwhat-ropus copus1-rnope; do
    bad "pipelines: spec '$pl_spec' that does not compile is refused" \
        "does not compile as a --pipeline spec" "agents.strummer.pipelines.default" <<EOF
agents:
  strummer:
    pipelines: {default: $pl_spec}
EOF
done
bad "pipelines: a malformed spec is refused" "must be an inline --pipeline spec" <<'EOF'
agents:
  strummer:
    pipelines: {default: copus-}
EOF
for pl_spec in ropus csonnet csonnet-mopus; do
    bad "pipelines: spec '$pl_spec' without both c and r is refused" \
        "needs at least one c (code) and one r (review) segment" <<EOF
agents:
  strummer:
    pipelines: {default: $pl_spec}
EOF
done
bad "pipelines: a non-mapping value is refused" "must be a non-empty mapping" <<'EOF'
agents:
  strummer:
    pipelines: copus1-ropus1
EOF
for pl_co in "preset: deep" "harness: claude" "model: opus"; do
    bad "pipelines: refused beside ${pl_co%%:*}" \
        "agents.strummer.${pl_co%%:*}: not allowed alongside 'pipelines'" <<EOF
agents:
  strummer:
    pipelines: {default: copus1-ropus1}
    $pl_co
EOF
done
# fleet.yaml beside pipelines is still refused even when the persona
# sets the same key too: the frontmatter is ignored, fleet.yaml is not.
bad "pipelines: fleet.yaml harness refused even beside frontmatter's" \
    "agents.strummer.harness: not allowed alongside 'pipelines'" <<'EOF'
agents:
  strummer:
    persona: strum-all.md
    harness: claude
    pipelines: {default: copus1-ropus1}
EOF
for pl_field in review-brief finalize; do
    bad "pipelines: $pl_field without pipelines is refused" \
        "agents.strummer.$pl_field: only valid alongside 'pipelines'" <<EOF
agents:
  strummer:
    $pl_field: strummer-brief.txt
EOF
    bad "pipelines: $pl_field naming a missing file is refused" \
        "agents.strummer.$pl_field: file '$pl_personas/nosuch.txt' does not exist" <<EOF
agents:
  strummer:
    pipelines: {default: copus1-ropus1}
    $pl_field: nosuch.txt
EOF
    bad "pipelines: $pl_field as a path is refused" "must be a bare filename" <<EOF
agents:
  strummer:
    pipelines: {default: copus1-ropus1}
    $pl_field: ../strummer-brief.txt
EOF
    bad "pipelines: $pl_field on a handler seat is refused" \
        "agents.notifier.$pl_field: not allowed alongside 'handler: exec'" <<EOF
agents:
  notifier:
    handler: exec
    command: real-handler
    $pl_field: strummer-brief.txt
EOF
done
bad "pipelines: on a handler seat is refused" \
    "agents.notifier.pipelines: not allowed alongside 'handler: exec'" <<'EOF'
agents:
  notifier:
    handler: exec
    command: real-handler
    pipelines: {default: copus1-ropus1}
EOF
printf -- '---\npipelines: {default: copus1-ropus1}\n---\nStrums.\n' > "$pl_personas/strum-p.md"
bad "pipelines: persona frontmatter cannot carry pipelines" "frontmatter.pipelines: unknown key" <<'EOF'
agents:
  strummer:
    persona: strum-p.md
EOF
rm -f -- "$pl_personas"/strummer.md "$pl_personas"/strummer-brief.txt \
    "$pl_personas"/strummer-finalize.sh "$pl_personas"/strum-[hmtp].md \
    "$pl_personas"/strum-all.md
if [[ -n "$pl_saved_presets" ]]; then
    export FORK_SANDBOX_PRESETS_DIR="$pl_saved_presets"
else
    unset FORK_SANDBOX_PRESETS_DIR
fi

printf '\n== dispatcher wiring ==\n'

dispatcher="$repo_dir/scripts/fork-sandbox"
if [[ -x "$dispatcher" ]]; then
    "$dispatcher" fleet check >/dev/null 2>&1; disp_rc=$?
    check "fork-sandbox fleet check routes to the fleet script" "0" "$disp_rc"
    disp_roster="$("$dispatcher" fleet roster 2>&1)"
    check "fork-sandbox fleet roster output matches direct invocation" "$roster_out" "$disp_roster"
    disp_help="$("$dispatcher" fleet --help 2>&1)"
    contains "fork-sandbox fleet --help reaches the fleet script's header" "$disp_help" "fork-sandbox-fleet.sh"
    disp_mail_root="$(mktemp -d)"
    tmpdirs+=("$disp_mail_root")
    disp_teardown="$(FORK_SANDBOX_MAIL_ROOT="$disp_mail_root" "$dispatcher" fleet teardown --all 2>&1)"; disp_teardown_rc=$?
    check "fork-sandbox fleet teardown --all (empty root) routes through and exits 0" "0" "$disp_teardown_rc"
    contains "fork-sandbox fleet teardown --all (empty root) reports nothing to tear down" "$disp_teardown" "nothing to tear down"
else
    no "dispatcher wiring" "scripts/fork-sandbox is not executable"
fi

printf '\n== parser standalone: malformed YAML is a precise error, not a traceback ==\n'

malformed="$FORK_SANDBOX_FLEET_FILE_DIR/malformed.yaml"
printf 'agents: [\n' > "$malformed"
parse_err="$(python3 "$parse" check "$malformed" "$malformed" "$FORK_SANDBOX_PERSONAS_DIR" 2>&1)"; parse_rc=$?
check "parser standalone: malformed YAML exits 1" "1" "$parse_rc"
contains "parser standalone: names the YAML problem" "$parse_err" "not valid YAML"
case "$parse_err" in
    *"Traceback"*) no "parser standalone: no python traceback leaks out" "$parse_err" ;;
    *) ok "parser standalone: no python traceback leaks out" ;;
esac

printf '\n%s passed, %s failed\n' "$pass" "$fail"
(( fail == 0 )) || exit 1
