#!/usr/bin/env bash
# fork-task-test.sh — Exercise fork-task.sh's --sol shorthand, which reads
# its model id from aliases.conf rather than a hardcoded slug, its
# --harness agy launch and refusals, and its session-lineage recording in
# the agent registry (session_id, parent_session_id, relation).
#
# Usage: tests/fork-task-test.sh
#
# fork-task.sh launches a real tmux window/pane once its flags and paths
# validate. The --sol tests stay scoped to what happens before that: --sol's
# aliases.conf lookup runs during flag parsing, before project-path or
# handoff-file are even checked, so a refusal or a successful resolution
# both surface without needing a tmux server or a real project. The
# session-lineage tests need to reach the launch itself, so they stub tmux
# (and claude/codex) on PATH and point the registry at a scratch file via
# $FORK_TASK_REGISTRY -- never a real tmux server or the real registry.
# They also cover every caller spelling of an existing resume/continue
# that fork-task.sh must recognize and leave alone: --session-id,
# --session-id=<id>, --resume, -r, --resume=<id>, --continue, -c.

set -uo pipefail

repo_dir="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
launcher="$repo_dir/scripts/fork-task.sh"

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

tmp="$(mktemp -d)"
tmpdirs+=("$tmp")
export FORK_SANDBOX_CONFIG_DIR="$tmp/config"
mkdir -p "$FORK_SANDBOX_CONFIG_DIR"

printf '== fork-task.sh --sol: reads its model from aliases.conf ==\n'

err="$tmp/err"
if "$launcher" --sol /no/such/project /no/such/handoff > /dev/null 2>"$err"; then
    no "--sol without a codex sol line is refused"
else
    case "$(cat "$err")" in
        *"aliases.conf"*"codex sol"*)
            ok "--sol without a codex sol line names the file and the line to add" ;;
        *) no "--sol without a codex sol line names the file and the line to add" \
            "$(cat "$err")" ;;
    esac
fi

# --help must win over --sol's own refusal, regardless of where it falls in
# the argument list -- a user asking for usage should see it even with no
# codex sol line in aliases.conf, and even before --help is reached in the
# option loop.
if out="$("$launcher" --sol --help 2>"$err")"; then
    case "$out" in
        *"Usage: fork-task.sh"*)
            ok "--sol --help shows usage instead of refusing on the missing alias" ;;
        *) no "--sol --help shows usage instead of refusing on the missing alias" "$out" ;;
    esac
else
    no "--sol --help shows usage instead of refusing on the missing alias" \
        "$(cat "$err")"
fi

cat > "$FORK_SANDBOX_CONFIG_DIR/aliases.conf" <<'ALIASES'
# harness  alias  model-id
codex sol gpt-6-sol
ALIASES

# With the line present, --sol resolves during flag parsing and the run
# proceeds to the next validation step (the project path) instead of
# refusing on --sol itself -- the one observable difference that does not
# require a real tmux server.
out="$("$launcher" --sol /no/such/project /no/such/handoff 2>&1)"
case "$out" in
    *"project path '/no/such/project' is not a directory"*)
        ok "--sol with a codex sol line resolves and falls through to the next check" ;;
    *"aliases.conf"*)
        no "--sol with a codex sol line resolves and falls through to the next check" \
            "still refused on --sol: $out" ;;
    *) no "--sol with a codex sol line resolves and falls through to the next check" "$out" ;;
esac

# A codex sol line for a DIFFERENT harness must not satisfy --sol -- the
# lookup is harness-scoped, exactly like resolve_model's own aliases.conf
# lookup in fork-sandbox.sh.
cat > "$FORK_SANDBOX_CONFIG_DIR/aliases.conf" <<'ALIASES'
pi sol provider/pi-sol
ALIASES
if "$launcher" --sol /no/such/project /no/such/handoff > /dev/null 2>"$err"; then
    no "a codex sol line is required, not just any harness's sol line"
else
    case "$(cat "$err")" in
        *"aliases.conf"*"codex sol"*)
            ok "a codex sol line is required, not just any harness's sol line" ;;
        *) no "a codex sol line is required, not just any harness's sol line" \
            "$(cat "$err")" ;;
    esac
fi

printf '\n== fork-task.sh: session lineage recorded in the agent registry ==\n'

# These tests reach the tmux launch itself, unlike the --sol tests above, so
# tmux (and claude/codex) are stubbed on PATH. The tmux stub logs every
# argument it was given (one per line, so the final argument, the full
# launch command, is the log's last line), then actually EXECUTES that
# final argument -- exactly like real tmux spawns the pane's shell command
# -- so the stubbed claude/codex underneath it runs for real and can record
# its own argv. That is what lets these tests assert on the argv the
# stubbed launch actually received, rather than pattern-matching the
# shell-quoted command string (which can pass even when quoting or word
# splitting would have delivered a different argv to the real program).
# The stub still prints a fixed pane id, exactly like a real
# `tmux new-window -P -F '#{pane_id}' ...` would.
stub_bin="$tmp/stubbin"
mkdir -p "$stub_bin"
tmux_log="$tmp/tmux.log"
claude_argv_log="$tmp/claude-argv.log"
codex_argv_log="$tmp/codex-argv.log"

cat > "$stub_bin/tmux" <<'STUB'
#!/usr/bin/env bash
: > "${TMUX_STUB_LOG:?TMUX_STUB_LOG must be set}"
for a in "$@"; do printf '%s\n' "$a" >> "$TMUX_STUB_LOG"; done
case "$1" in
    has-session) exit "${TMUX_STUB_HAS_SESSION_RC:-1}" ;;
    list-sessions) echo "  (none)" ;;
    *)
        eval "${@: -1}" >/dev/null 2>&1
        echo "%99"
        ;;
esac
STUB
chmod +x "$stub_bin/tmux"

# Each stub truncates its own argv log at the start of every invocation, so
# a test only ever sees the argv from its own launch, not a stale one left
# over from an earlier test.
cat > "$stub_bin/claude" <<'STUB'
#!/usr/bin/env bash
: > "${CLAUDE_STUB_LOG:?CLAUDE_STUB_LOG must be set}"
for a in "$@"; do printf '%s\n' "$a" >> "$CLAUDE_STUB_LOG"; done
exit 0
STUB
chmod +x "$stub_bin/claude"

cat > "$stub_bin/codex" <<'STUB'
#!/usr/bin/env bash
: > "${CODEX_STUB_LOG:?CODEX_STUB_LOG must be set}"
for a in "$@"; do printf '%s\n' "$a" >> "$CODEX_STUB_LOG"; done
exit 0
STUB
chmod +x "$stub_bin/codex"

export PATH="$stub_bin:$PATH"
export TMUX_STUB_LOG="$tmux_log"
export CLAUDE_STUB_LOG="$claude_argv_log"
export CODEX_STUB_LOG="$codex_argv_log"

# Look up the value that follows a given flag in an argv-per-line log file
# written by the claude/codex stubs above.
argv_value_after() {
    awk -v flag="$2" 'found { print; exit } $0 == flag { found=1 }' "$1"
}

lineage_project="$tmp/lineage-project"
mkdir -p "$lineage_project"
lineage_handoff="$tmp/lineage-handoff.md"
printf 'handoff\n' > "$lineage_handoff"

uuid_re='^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'

# A plain claude launch: the registry's session_id is a fresh, valid UUID,
# and it is the very same UUID the stubbed claude process actually received
# via --session-id -- not a second, unrelated one, and not merely a string
# that appears somewhere in the shell-quoted launch command.
reg="$tmp/registry-session-id.jsonl"
: > "$tmux_log"
if ! out="$(env -u CLAUDE_CODE_SESSION_ID FORK_TASK_REGISTRY="$reg" "$launcher" "$lineage_project" "$lineage_handoff" 2>&1)"; then
    no "a claude launch's registry line has session_id matching the launch command" "$out"
else
    reg_id="$(jq -r '.session_id' "$reg")"
    argv_id="$(argv_value_after "$claude_argv_log" --session-id)"
    if [[ "$reg_id" =~ $uuid_re ]] && [[ "$reg_id" == "$argv_id" ]]; then
        ok "a claude launch's registry line has session_id matching the launch command"
    else
        no "a claude launch's registry line has session_id matching the launch command" \
            "registry session_id='$reg_id' claude received --session-id '$argv_id'"
    fi
fi

# parent_session_id mirrors $CLAUDE_CODE_SESSION_ID when the launcher has one...
reg="$tmp/registry-parent-set.jsonl"
CLAUDE_CODE_SESSION_ID="parent-xyz-123" FORK_TASK_REGISTRY="$reg" \
    "$launcher" "$lineage_project" "$lineage_handoff" > /dev/null 2>"$err"
parent_id="$(jq -r '.parent_session_id' "$reg" 2>/dev/null)"
if [[ "$parent_id" == "parent-xyz-123" ]]; then
    ok "parent_session_id equals CLAUDE_CODE_SESSION_ID when set"
else
    no "parent_session_id equals CLAUDE_CODE_SESSION_ID when set" "got '$parent_id': $(cat "$err")"
fi

# ...and is null, not empty-string, when the launcher has none.
reg="$tmp/registry-parent-unset.jsonl"
env -u CLAUDE_CODE_SESSION_ID FORK_TASK_REGISTRY="$reg" \
    "$launcher" "$lineage_project" "$lineage_handoff" > /dev/null 2>"$err"
parent_id="$(jq -r '.parent_session_id' "$reg" 2>/dev/null)"
if [[ "$parent_id" == "null" ]]; then
    ok "parent_session_id is null when CLAUDE_CODE_SESSION_ID is unset"
else
    no "parent_session_id is null when CLAUDE_CODE_SESSION_ID is unset" "got '$parent_id': $(cat "$err")"
fi

# relation defaults to delegation...
reg="$tmp/registry-relation-default.jsonl"
FORK_TASK_REGISTRY="$reg" "$launcher" "$lineage_project" "$lineage_handoff" > /dev/null 2>"$err"
relation_val="$(jq -r '.relation' "$reg" 2>/dev/null)"
if [[ "$relation_val" == "delegation" ]]; then
    ok "relation defaults to delegation"
else
    no "relation defaults to delegation" "got '$relation_val': $(cat "$err")"
fi

# ...and --relation continuation records continuation.
reg="$tmp/registry-relation-continuation.jsonl"
FORK_TASK_REGISTRY="$reg" "$launcher" --relation continuation "$lineage_project" "$lineage_handoff" > /dev/null 2>"$err"
relation_val="$(jq -r '.relation' "$reg" 2>/dev/null)"
if [[ "$relation_val" == "continuation" ]]; then
    ok "--relation continuation records relation: continuation"
else
    no "--relation continuation records relation: continuation" "got '$relation_val': $(cat "$err")"
fi

# --relation bogus is refused before anything launches: no tmux call, no
# registry line, and a clear error naming the allowed values.
reg="$tmp/registry-relation-bogus.jsonl"
: > "$tmux_log"
if "$launcher" --relation bogus "$lineage_project" "$lineage_handoff" > /dev/null 2>"$err"; then
    no "--relation bogus is refused, with nothing launched and no registry line"
elif [[ -s "$tmux_log" || -e "$reg" ]]; then
    no "--relation bogus is refused, with nothing launched and no registry line" \
        "tmux_log or registry file was written: $(cat "$err")"
else
    case "$(cat "$err")" in
        *"continuation or delegation"*)
            ok "--relation bogus is refused, with nothing launched and no registry line" ;;
        *) no "--relation bogus is refused, with nothing launched and no registry line" "$(cat "$err")" ;;
    esac
fi

# A codex launch has no --session-id flag to give, so it always records null,
# and the stubbed codex process never receives one either.
reg="$tmp/registry-codex.jsonl"
: > "$codex_argv_log"
FORK_TASK_REGISTRY="$reg" "$launcher" --harness codex "$lineage_project" "$lineage_handoff" > /dev/null 2>"$err"
reg_id="$(jq -r '.session_id' "$reg" 2>/dev/null)"
if [[ "$reg_id" == "null" ]] && ! grep -qx -- '--session-id' "$codex_argv_log"; then
    ok "a codex launch records session_id: null"
else
    no "a codex launch records session_id: null" \
        "registry session_id='$reg_id' codex argv: $(cat "$codex_argv_log") : $(cat "$err")"
fi

# A caller-supplied --session-id inside --claude-args is recorded as-is and
# not duplicated by a second, generated --session-id -- the stubbed claude
# process receives exactly one --session-id flag, with the caller's value.
reg="$tmp/registry-caller-session-id.jsonl"
: > "$tmux_log"
caller_uuid="11111111-1111-1111-1111-111111111111"
FORK_TASK_REGISTRY="$reg" "$launcher" --claude-args "--session-id $caller_uuid" \
    "$lineage_project" "$lineage_handoff" > /dev/null 2>"$err"
occurrences="$(grep -cx -- '--session-id' "$claude_argv_log")"
argv_id="$(argv_value_after "$claude_argv_log" --session-id)"
reg_id="$(jq -r '.session_id' "$reg" 2>/dev/null)"
if [[ "$occurrences" == "1" && "$argv_id" == "$caller_uuid" && "$reg_id" == "$caller_uuid" ]]; then
    ok "a caller-supplied --session-id in --claude-args is recorded, not duplicated"
else
    no "a caller-supplied --session-id in --claude-args is recorded, not duplicated" \
        "occurrences=$occurrences claude received --session-id '$argv_id' registry session_id='$reg_id': $(cat "$err")"
fi

# The same, but with the caller using --session-id=<uuid> (equals form)
# instead of two words -- this must be recognized too, not treated as
# unrecognized and given a second, generated --session-id.
reg="$tmp/registry-caller-session-id-eq.jsonl"
: > "$tmux_log"
caller_uuid="22222222-2222-2222-2222-222222222222"
FORK_TASK_REGISTRY="$reg" "$launcher" --claude-args "--session-id=$caller_uuid" \
    "$lineage_project" "$lineage_handoff" > /dev/null 2>"$err"
occurrences="$(grep -cx -- '--session-id' "$claude_argv_log")"
eq_occurrences="$(grep -c -- "^--session-id=$caller_uuid\$" "$claude_argv_log")"
reg_id="$(jq -r '.session_id' "$reg" 2>/dev/null)"
if [[ "$occurrences" == "0" && "$eq_occurrences" == "1" && "$reg_id" == "$caller_uuid" ]]; then
    ok "a caller-supplied --session-id=<uuid> in --claude-args is recorded, not duplicated"
else
    no "a caller-supplied --session-id=<uuid> in --claude-args is recorded, not duplicated" \
        "occurrences=$occurrences eq_occurrences=$eq_occurrences registry session_id='$reg_id': $(cat "$err")"
fi

# A caller-supplied -c (short --continue) in --claude-args must be treated
# the same as --continue: no second --session-id injected. claude refuses
# --session-id alongside --continue/--resume unless --fork-session is also
# given, so injecting one here would kill the launch outright.
reg="$tmp/registry-caller-dash-c.jsonl"
: > "$tmux_log"
: > "$claude_argv_log"
FORK_TASK_REGISTRY="$reg" "$launcher" --claude-args "-c" \
    "$lineage_project" "$lineage_handoff" > /dev/null 2>"$err"
occurrences="$(grep -cx -- '--session-id' "$claude_argv_log")"
reg_id="$(jq -r '.session_id' "$reg" 2>/dev/null)"
if [[ "$occurrences" == "0" && "$reg_id" == "null" ]]; then
    ok "a caller-supplied -c in --claude-args is not given a second --session-id"
else
    no "a caller-supplied -c in --claude-args is not given a second --session-id" \
        "occurrences=$occurrences registry session_id='$reg_id': $(cat "$err")"
fi

# The same, but with -r <id> (short --resume with a value) -- the caller's
# id is claude's resume target, not the new session's id, so the registry
# still records session_id: null, and no --session-id is injected.
reg="$tmp/registry-caller-dash-r.jsonl"
: > "$tmux_log"
: > "$claude_argv_log"
resume_uuid="33333333-3333-3333-3333-333333333333"
FORK_TASK_REGISTRY="$reg" "$launcher" --claude-args "-r $resume_uuid" \
    "$lineage_project" "$lineage_handoff" > /dev/null 2>"$err"
occurrences="$(grep -cx -- '--session-id' "$claude_argv_log")"
reg_id="$(jq -r '.session_id' "$reg" 2>/dev/null)"
if [[ "$occurrences" == "0" && "$reg_id" == "null" ]]; then
    ok "a caller-supplied -r <id> in --claude-args is not given a second --session-id"
else
    no "a caller-supplied -r <id> in --claude-args is not given a second --session-id" \
        "occurrences=$occurrences registry session_id='$reg_id': $(cat "$err")"
fi

# The same, but with --resume=<id> (equals form) -- must be recognized too,
# not treated as unrecognized and given a second, generated --session-id.
reg="$tmp/registry-caller-resume-eq.jsonl"
: > "$tmux_log"
: > "$claude_argv_log"
resume_uuid="44444444-4444-4444-4444-444444444444"
FORK_TASK_REGISTRY="$reg" "$launcher" --claude-args "--resume=$resume_uuid" \
    "$lineage_project" "$lineage_handoff" > /dev/null 2>"$err"
occurrences="$(grep -cx -- '--session-id' "$claude_argv_log")"
reg_id="$(jq -r '.session_id' "$reg" 2>/dev/null)"
if [[ "$occurrences" == "0" && "$reg_id" == "null" ]]; then
    ok "a caller-supplied --resume=<id> in --claude-args is not given a second --session-id"
else
    no "a caller-supplied --resume=<id> in --claude-args is not given a second --session-id" \
        "occurrences=$occurrences registry session_id='$reg_id': $(cat "$err")"
fi

printf '\n== fork-task.sh: a fork keeps the caller'"'"'s Claude account ==\n'

acct_a="$tmp/claude-acct-a"
acct_b="$tmp/claude-acct-b"
mkdir -p "$acct_a" "$acct_b"
acct_a="$(realpath "$acct_a")"
acct_b="$(realpath "$acct_b")"

# With no --claude-config-dir, a caller's $CLAUDE_CONFIG_DIR carries over to
# the new session: it is recorded and reaches the launch command.
reg="$tmp/registry-config-inherit.jsonl"
: > "$tmux_log"
CLAUDE_CONFIG_DIR="$acct_a" FORK_TASK_REGISTRY="$reg" \
    "$launcher" "$lineage_project" "$lineage_handoff" > /dev/null 2>"$err"
got="$(jq -r '.claude_config_dir' "$reg" 2>/dev/null)"
if [[ "$got" == "$acct_a" ]] && grep -q -- "CLAUDE_CONFIG_DIR=$acct_a" "$tmux_log"; then
    ok "a claude fork inherits the caller's CLAUDE_CONFIG_DIR"
else
    no "a claude fork inherits the caller's CLAUDE_CONFIG_DIR" \
        "registry claude_config_dir='$got': $(cat "$err")"
fi

# An explicit --claude-config-dir still wins over the caller's own.
reg="$tmp/registry-config-explicit.jsonl"
: > "$tmux_log"
CLAUDE_CONFIG_DIR="$acct_a" FORK_TASK_REGISTRY="$reg" \
    "$launcher" --claude-config-dir "$acct_b" "$lineage_project" "$lineage_handoff" \
    > /dev/null 2>"$err"
got="$(jq -r '.claude_config_dir' "$reg" 2>/dev/null)"
if [[ "$got" == "$acct_b" ]] && ! grep -q -- "CLAUDE_CONFIG_DIR=$acct_a" "$tmux_log"; then
    ok "an explicit --claude-config-dir overrides the inherited one"
else
    no "an explicit --claude-config-dir overrides the inherited one" \
        "registry claude_config_dir='$got': $(cat "$err")"
fi

# --session targets another tmux session, whose windows inherit that
# session's environment: the caller's CLAUDE_CONFIG_DIR is not injected.
reg="$tmp/registry-config-session.jsonl"
: > "$tmux_log"
CLAUDE_CONFIG_DIR="$acct_a" FORK_TASK_REGISTRY="$reg" TMUX_STUB_HAS_SESSION_RC=0 \
    "$launcher" --session other "$lineage_project" "$lineage_handoff" > /dev/null 2>"$err"
got="$(jq -r '.claude_config_dir' "$reg" 2>/dev/null)"
if [[ -s "$reg" && "$got" == "" ]] && grep -qx -- 'other:' "$tmux_log" \
    && ! grep -q -- "CLAUDE_CONFIG_DIR=" "$tmux_log"; then
    ok "--session does not inject the caller's CLAUDE_CONFIG_DIR"
else
    no "--session does not inject the caller's CLAUDE_CONFIG_DIR" \
        "registry claude_config_dir='$got' tmux: $(cat "$tmux_log"): $(cat "$err")"
fi

# An explicit --claude-config-dir still applies with --session.
reg="$tmp/registry-config-session-explicit.jsonl"
: > "$tmux_log"
CLAUDE_CONFIG_DIR="$acct_a" FORK_TASK_REGISTRY="$reg" TMUX_STUB_HAS_SESSION_RC=0 \
    "$launcher" --session other --claude-config-dir "$acct_b" \
    "$lineage_project" "$lineage_handoff" > /dev/null 2>"$err"
got="$(jq -r '.claude_config_dir' "$reg" 2>/dev/null)"
if [[ "$got" == "$acct_b" ]] && grep -q -- "CLAUDE_CONFIG_DIR=$acct_b" "$tmux_log" \
    && ! grep -q -- "CLAUDE_CONFIG_DIR=$acct_a" "$tmux_log"; then
    ok "--session with an explicit --claude-config-dir uses that dir"
else
    no "--session with an explicit --claude-config-dir uses that dir" \
        "registry claude_config_dir='$got': $(cat "$err")"
fi

# A codex fork has no Claude account to keep: the caller's variable is not
# an error there and is not recorded.
reg="$tmp/registry-config-codex.jsonl"
CLAUDE_CONFIG_DIR="$acct_a" FORK_TASK_REGISTRY="$reg" \
    "$launcher" --harness codex "$lineage_project" "$lineage_handoff" > /dev/null 2>"$err"
got="$(jq -r '.claude_config_dir' "$reg" 2>/dev/null)"
if [[ "$got" == "" ]]; then
    ok "a codex fork ignores the caller's CLAUDE_CONFIG_DIR"
else
    no "a codex fork ignores the caller's CLAUDE_CONFIG_DIR" \
        "registry claude_config_dir='$got': $(cat "$err")"
fi

# No variable, no flag: nothing is recorded, as before.
reg="$tmp/registry-config-unset.jsonl"
env -u CLAUDE_CONFIG_DIR FORK_TASK_REGISTRY="$reg" \
    "$launcher" "$lineage_project" "$lineage_handoff" > /dev/null 2>"$err"
got="$(jq -r '.claude_config_dir' "$reg" 2>/dev/null)"
if [[ "$got" == "" ]]; then
    ok "with no CLAUDE_CONFIG_DIR, a claude fork records no config dir"
else
    no "with no CLAUDE_CONFIG_DIR, a claude fork records no config dir" \
        "registry claude_config_dir='$got': $(cat "$err")"
fi

printf '\n== fork-task.sh --ack: launch handshake ==\n'

# Without --ack the prompt header and output are exactly what they were.
: > "$tmux_log"
out_plain="$(FORK_TASK_REGISTRY="$tmp/reg-ack0.jsonl" "$launcher" "$lineage_project" "$lineage_handoff" 2>&1)"
prompt_plain="$(grep -o '[^ ]*fork-prompt-[^ ]*\.md' "$tmux_log" | head -1 | tr -d "\\\\")"
expected_header="$(printf 'Your handoff doc is below, and it lives at %s\non disk. Keep that path: the session that launched you can\nstill edit it, and may tell you it has been updated and ask\nyou to read it again.\n\n---\n' "$lineage_handoff")"
if [[ -f "$prompt_plain" && "$(head -n 7 "$prompt_plain")" == "$expected_header" ]]; then
    ok "no --ack: prompt header is unchanged"
else
    no "no --ack: prompt header is unchanged" "$(head -n 8 "$prompt_plain" 2>&1)"
fi
case "$out_plain" in
    *"Ack token"*) no "no --ack: output has no ack token" "$out_plain" ;;
    *) ok "no --ack: output has no ack token" ;;
esac

ack_tokens=()
ack_cleanup() { local t; for t in "${ack_tokens[@]-}"; do [[ -n "$t" ]] && rm -f -- "/var/tmp/claude-scratch/forks/acks/$t"; done; }
trap 'ack_cleanup; cleanup' EXIT

for h in claude codex; do
    : > "$tmux_log"; : > "$claude_argv_log"; : > "$codex_argv_log"
    out_ack="$(FORK_TASK_REGISTRY="$tmp/reg-ack-$h.jsonl" "$launcher" --ack --harness "$h" "$lineage_project" "$lineage_handoff" 2>&1)"
    tok="$(sed -n 's/^Ack token: //p' <<<"$out_ack")"
    ack_tokens+=("$tok")
    if [[ "$tok" =~ ^ack-[0-9a-f]{24}$ && -f "/var/tmp/claude-scratch/forks/acks/$tok" ]]; then
        ok "--ack ($h) prints a token and creates a pending ack file"
    else
        no "--ack ($h) prints a token and creates a pending ack file" "$out_ack"
    fi
    if [[ "$h" == claude ]]; then
        # shellcheck disable=SC2016  # literal backticks in the expected text
        ack_line="run \`fork-task-ack.sh $tok\`"
        pf="$(grep -o '[^ ]*fork-prompt-[^ ]*\.md' "$tmux_log" | head -1 | tr -d "\\\\")"
        # The prompt temp file is consumed by the stub claude's stdin; the
        # file itself remains on disk.
        if [[ -f "$pf" ]] && grep -qF "$ack_line" "$pf" && grep -q '^Your handoff doc is below' "$pf"; then
            ok "--ack (claude) puts the ack instruction in the prompt header"
        else
            no "--ack (claude) puts the ack instruction in the prompt header" "pf=$pf"
        fi
    elif grep -qF "fork-task-ack.sh $tok" "$codex_argv_log"; then
        ok "--ack (codex) puts the ack instruction in the prompt argument"
    else
        no "--ack (codex) puts the ack instruction in the prompt argument" "$(cat "$codex_argv_log")"
    fi
done

: > "$tmux_log"
if "$launcher" --ack --sandboxed "$lineage_project" "$lineage_handoff" >/dev/null 2>"$err"; then
    no "--ack --sandboxed is refused"
elif [[ -s "$tmux_log" ]] || ! grep -q -- '--ack' "$err"; then
    no "--ack --sandboxed is refused" "$(cat "$err")"
else
    ok "--ack --sandboxed is refused"
fi

printf '\n== fork-task.sh --harness agy ==\n'

# The agy stub records its argv NUL-separated, since the -i prompt is
# multi-line.
agy_argv_log="$tmp/agy-argv.log"
cat > "$stub_bin/agy" <<'STUB'
#!/usr/bin/env bash
printf '%s\0' "$@" > "${AGY_STUB_LOG:?AGY_STUB_LOG must be set}"
exit 0
STUB
chmod +x "$stub_bin/agy"
export AGY_STUB_LOG="$agy_argv_log"
agy_argv=()
read_agy_argv() { agy_argv=(); [[ -s "$agy_argv_log" ]] && mapfile -d '' -t agy_argv < "$agy_argv_log"; }

# A handoff full of shell metacharacters must reach agy byte for byte.
agy_handoff="$tmp/agy-handoff.md"
cat > "$agy_handoff" <<'DOC'
# Handoff with "double" and 'single' quotes
$HOME `uname` $(echo nope) \backslash; & | > <
DOC
reg="$tmp/registry-agy.jsonl"
: > "$agy_argv_log"
if ! out="$(FORK_TASK_REGISTRY="$reg" "$launcher" --harness agy --model neon \
        "$lineage_project" "$agy_handoff" 2>&1)"; then
    no "--harness agy --model neon launches" "$out"
else
    read_agy_argv
    if [[ "${#agy_argv[@]}" == 4 && "${agy_argv[0]}" == --model \
        && "${agy_argv[1]}" == gemini-4-neon && "${agy_argv[2]}" == -i ]]; then
        ok "--harness agy --model neon runs agy --model gemini-4-neon -i <prompt>"
    else
        no "--harness agy --model neon runs agy --model gemini-4-neon -i <prompt>" \
            "argv: $(tr '\0' '|' < "$agy_argv_log")"
    fi
    prompt="${agy_argv[3]:-}"
    if [[ "$prompt" == "Your handoff doc is below, and it lives at $agy_handoff"* \
        && "$prompt" == *"$(cat "$agy_handoff")" ]]; then
        ok "agy's -i prompt is the header plus the handoff, verbatim"
    else
        no "agy's -i prompt is the header plus the handoff, verbatim" "$prompt"
    fi
    if ! grep -qF 'single' "$tmux_log"; then
        ok "the handoff text is not part of the tmux command"
    else
        no "the handoff text is not part of the tmux command" "$(tail -1 "$tmux_log")"
    fi
    if [[ "$(jq -r '"\(.harness) \(.session_id)"' "$reg" 2>/dev/null)" == "agy null" ]]; then
        ok "an agy launch is recorded with harness agy and session_id null"
    else
        no "an agy launch is recorded with harness agy and session_id null" "$(cat "$reg")"
    fi
fi

for tier in hydrogen carbon gemini-4-custom; do
    : > "$agy_argv_log"
    FORK_TASK_REGISTRY="$tmp/registry-agy-tier.jsonl" "$launcher" --harness agy \
        --model "$tier" "$lineage_project" "$lineage_handoff" >/dev/null 2>"$err"
    read_agy_argv
    want="$tier"; [[ "$tier" == gemini-* ]] || want="gemini-4-$tier"
    if [[ "${agy_argv[1]:-}" == "$want" ]]; then
        ok "--model $tier reaches agy as $want"
    else
        no "--model $tier reaches agy as $want" "argv: $(tr '\0' '|' < "$agy_argv_log") $(cat "$err")"
    fi
done

reg="$tmp/registry-claude-harness.jsonl"
FORK_TASK_REGISTRY="$reg" "$launcher" "$lineage_project" "$lineage_handoff" >/dev/null 2>"$err"
if [[ "$(jq -r .harness "$reg" 2>/dev/null)" == claude ]]; then
    ok "a claude launch is recorded with harness claude"
else
    no "a claude launch is recorded with harness claude" "$(cat "$reg") $(cat "$err")"
fi

reg="$tmp/registry-agy-parent.jsonl"
env -u CLAUDE_CODE_SESSION_ID ANTIGRAVITY_CONVERSATION_ID=conv-parent FORK_TASK_REGISTRY="$reg" \
    "$launcher" --harness agy --model neon "$lineage_project" "$lineage_handoff" >/dev/null 2>"$err"
if [[ "$(jq -r .parent_session_id "$reg" 2>/dev/null)" == conv-parent ]]; then
    ok "an agy launcher's ANTIGRAVITY_CONVERSATION_ID is the parent_session_id"
else
    no "an agy launcher's ANTIGRAVITY_CONVERSATION_ID is the parent_session_id" "$(cat "$reg") $(cat "$err")"
fi

# refused <name> <expected stderr glob> <args...>: refused before any pane.
refused() {
    local name="$1" want="$2"
    shift 2
    : > "$tmux_log"
    # shellcheck disable=SC2053  # $want is a glob on purpose
    if FORK_TASK_REGISTRY="$tmp/registry-refused.jsonl" "$launcher" "$@" >/dev/null 2>"$err"; then
        no "$name" "launched"
    elif [[ -s "$tmux_log" ]]; then
        no "$name" "a pane was opened: $(cat "$err")"
    elif [[ "$(cat "$err")" != $want ]]; then
        no "$name" "$(cat "$err")"
    else
        ok "$name"
    fi
}
refused "--harness agy without --model is refused" "*requires --model*" \
    --harness agy "$lineage_project" "$lineage_handoff"
refused "--harness agy --sandboxed is refused" "*--sandboxed*agy*" \
    --harness agy --model neon --sandboxed "$lineage_project" "$lineage_handoff"
refused "--harness agy --claude-args is refused" "*--claude-args requires --harness claude*" \
    --harness agy --model neon --claude-args "--verbose" "$lineage_project" "$lineage_handoff"
refused "--harness agy --codex-args is refused" "*--codex-args requires --harness codex*" \
    --harness agy --model neon --codex-args "--full-auto" "$lineage_project" "$lineage_handoff"
refused "--harness agy --permission-mode is refused" "*--permission-mode requires --harness claude*" \
    --harness agy --model neon --permission-mode auto "$lineage_project" "$lineage_handoff"
big_handoff="$tmp/agy-big.md"
head -c 140000 /dev/zero | tr '\0' 'x' > "$big_handoff"
refused "a handoff too large for one argument is refused for agy" "*too large*" \
    --harness agy --model neon "$lineage_project" "$big_handoff"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
(( fail == 0 ))
