#!/usr/bin/env bash
# fork-sandbox-agy-test.sh — Exercise --harness agy (the Antigravity CLI)
# end to end against a STUB agy and a stub sandbox wrapper. Never the network.
#
# Usage: tests/fork-sandbox-agy-test.sh
#
# What it pins:
#   - the flags an agy leg is launched with (model slug, stream-json,
#     --dangerously-skip-permissions, session-only provider settings, the
#     prompt on stdin and no -p);
#   - success is the result's status being SUCCESS, never the exit code: a
#     stub that exits 0 with only a soft-deny notice on stderr and no result,
#     and one that exits 0 with status ERROR, are both failed legs;
#   - usage and cost come from the stream (Neon's published price; models with
#     no price report a null cost);
#   - no OAuth, keyring or ADC material reaches the sandbox: nothing from the
#     operator's own ~/.gemini or gcloud is bound, and agy.env may carry only
#     the API key and the base-URL override;
#   - a missing or keyless agy.env is refused BEFORE the clone and the message
#     names the file;
#   - --k8s, --refresh-at and --session-state are refused for agy.

set -uo pipefail

export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null

repo_dir="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
launcher="$repo_dir/scripts/fork-sandbox.sh"
spec="$repo_dir/scripts/fork-sandbox-pipeline-spec.py"
# shellcheck source-path=SCRIPTDIR/../scripts
# shellcheck source=../scripts/fork-sandbox-lib.sh
# shellcheck disable=SC1091  # plain shellcheck cannot follow it; use -x
source "$repo_dir/scripts/fork-sandbox-lib.sh"

# Fixture runs are not real work: keep them out of the operator's run stats.
export FORK_SANDBOX_RUN_SOURCE=test

pass=0
fail=0
tmpdirs=()
fs_by_session_scratch="$(mktemp -d)"; tmpdirs+=("$fs_by_session_scratch")
export FORK_SANDBOX_BY_SESSION_DIR="$fs_by_session_scratch"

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
    if [[ "$2" == "$3" ]]; then ok "$1"; else no "$1" "expected '$2', got '$3'"; fi
}
contains() {
    case "$3" in *"$2"*) ok "$1" ;; *) no "$1" "expected '$2' in: $3" ;; esac
}
lacks() {
    case "$3" in *"$2"*) no "$1" "did not expect '$2' in: $3" ;; *) ok "$1" ;; esac
}

launcher_home="$(mktemp -d)"; tmpdirs+=("$launcher_home")
mkdir -p "$launcher_home/src"
# Operator login material that must never be reachable from an agy leg.
mkdir -p "$launcher_home/.gemini/antigravity-cli" "$launcher_home/.config/gcloud"
printf 'OAUTH-SENTINEL\n' > "$launcher_home/.gemini/antigravity-cli/oauth_creds.json"
printf 'ADC-SENTINEL\n' > "$launcher_home/.config/gcloud/application_default_credentials.json"
mkdir -p "$launcher_home/.claude/skills/commit-then-review" \
    "$launcher_home/.claude/skills/code-review-portable"

scratch="$(mktemp -d /var/tmp/claude-scratch/fs-agy-test.XXXXXX)"; tmpdirs+=("$scratch")
stub="$scratch/stub"; mkdir -p "$stub"
mode_file="$scratch/agy-mode"
argv_log="$scratch/sandbox-argv"
agy_log="$scratch/agy-argv"
agy_stdin="$scratch/agy-stdin"
agy_env="$scratch/agy-env"

# The sandbox wrapper: records its argv, then does what the real one does with
# --exec -- run the command in the clone dir with the env file's values and
# nothing else secret -- so the stub agy below really runs.
cat > "$stub/claude-sandboxed" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$argv_log"
args=("\$@"); i=0
while (( i < \${#args[@]} )) && [[ "\${args[\$i]}" != --exec ]]; do i=\$((i+1)); done
i=\$((i+1))
# Like the real wrapper: a clean environment holding the env file's values
# and nothing else secret -- the launcher's own variables do not cross.
envv=()
if [[ "\${args[\$i]}" == --env-file ]]; then
    while IFS= read -r l; do [[ "\$l" =~ ^[A-Z_]+= ]] && envv+=("\$l"); done < "\${args[\$((i+1))]}"
    i=\$((i+2))
fi
cd "\${args[\$i]}" && exec env -i PATH="\$PATH" HOME="\$HOME" "\${envv[@]}" "\${args[@]:\$((i+1))}"
STUB
cat > "$stub/sandbox-backend-fake-image" <<'STUB'
#!/usr/bin/env bash
if [[ "${1:-}" == "--capabilities" ]]; then printf 'toolchain=image\n'; fi
exit 0
STUB
# The stub agy: behaviour chosen by the mode file.
cat > "$stub/agy" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$agy_log"
cat > "$agy_stdin"
printf 'GEMINI_API_KEY=%s\nGOOGLE_APPLICATION_CREDENTIALS=%s\nGOOGLE_GEMINI_BASE_URL=%s\nAGY_CLI_DISABLE_AUTO_UPDATE=%s\n' \
    "\${GEMINI_API_KEY-}" "\${GOOGLE_APPLICATION_CREDENTIALS-}" "\${GOOGLE_GEMINI_BASE_URL-}" \
    "\${AGY_CLI_DISABLE_AUTO_UPDATE-}" > "$agy_env"
model=gemini-4-neon
while [[ \$# -gt 0 ]]; do [[ "\$1" == --model ]] && model="\$2"; shift; done
echo '{"event":"init","conversation_id":"conv-1","init":{"model":"'"\$model"'","tools":[]}}'
case "\$(cat "$mode_file")" in
success)
    # A leg that did work leaves a commit, so a review step has a range.
    [[ -e "$scratch/agy-commit" ]] && git -c user.name=agy -c user.email=agy@example.invalid \\
        commit -q --allow-empty -m "agy: work \$RANDOM"
    echo '{"event":"step_update","step_update":{"step_index":1,"state":"DONE"}}'
    echo '{"event":"result","result":{"conversation_id":"conv-1","status":"SUCCESS","response":"done","error":"","duration_seconds":3,"num_turns":4,"usage":{"input_tokens":1000000,"output_tokens":100000,"thinking_tokens":50000,"cache_read_tokens":400000,"total_tokens":1150000},"finished_reason":"stop"}}'
    ;;
approve)
    # A review leg that approves: the verdict file, then a SUCCESS result.
    printf 'APPROVED\n\nThe reviewed range is sound.\n\n## Report\nSound.\n' \
        > .git/review-verdict.md
    echo '{"event":"result","result":{"conversation_id":"conv-1","status":"SUCCESS","response":"done","error":"","duration_seconds":3,"num_turns":4,"usage":{"input_tokens":1000000,"output_tokens":100000,"thinking_tokens":50000,"cache_read_tokens":400000,"total_tokens":1150000},"finished_reason":"stop"}}'
    ;;
softdeny)
    # An action needed approval it could not get: soft-denied, notice on
    # stderr, run continues, exit 0, and NO result event.
    echo 'agy: permission denied for run_command (non-interactive); action skipped' >&2
    ;;
error)
    echo '{"event":"result","result":{"conversation_id":"conv-1","status":"ERROR","response":"","error":"agent executor error: quota","duration_seconds":1,"num_turns":1,"usage":{"input_tokens":0,"output_tokens":0,"thinking_tokens":0,"cache_read_tokens":0,"total_tokens":0},"finished_reason":"error"}}'
    ;;
canceled)
    echo '{"event":"result","result":{"conversation_id":"conv-1","status":"CANCELED","response":"","error":"","num_turns":1,"usage":{"input_tokens":5,"output_tokens":5,"thinking_tokens":0,"cache_read_tokens":0,"total_tokens":10}}}'
    ;;
esac
exit 0
STUB
chmod +x "$stub"/*

cfg="$scratch/cfg"; mkdir -p "$cfg"
install -m 600 /dev/null "$cfg/agy.env"
printf 'GEMINI_API_KEY=fake-gemini-key-AGY-SENTINEL\n' > "$cfg/agy.env"

new_project() {
    local d
    d="$(mktemp -d "$launcher_home/src/fs-agy-test.XXXXXX")"
    ( cd "$d" && git init -q -b main && git config user.email t@example.invalid \
        && git config user.name t && echo hi > f && git add f && git commit -q -m init ) >/dev/null 2>&1
    printf '%s' "$d"
}
proj="$(new_project)"; tmpdirs+=("$proj")
handoff="$scratch/handoff.md"
printf 'do the task AGY-BRIEF-SENTINEL-77d1\n' > "$handoff"

# run_agy <mode> <cfgdir> args... : a real foreground launch; sets run_out,
# run_rc and run_rd (the run directory, or empty).
run_agy() {
    local mode="$1" cdir="$2"; shift 2
    printf '%s' "$mode" > "$mode_file"
    : > "$argv_log"; : > "$agy_log"; rm -f "$agy_stdin" "$agy_env"
    run_out="$(HOME="$launcher_home" PATH="$stub:$PATH" FORK_SANDBOX_CONFIG_DIR="$cdir" \
        FORK_SANDBOX_BACKEND=fake-image \
        GOOGLE_APPLICATION_CREDENTIALS="$launcher_home/.config/gcloud/application_default_credentials.json" \
        timeout 90 "$launcher" --foreground "$@" "$proj" "$handoff" 2>&1)"
    run_rc=$?
    run_rd="$(printf '%s\n' "$run_out" | sed -n 's/^  run dir:  *//p' | head -1)"
    [[ -n "$run_rd" ]] && tmpdirs+=("$run_rd")
}

printf '== lib: tier tokens, prices, result reading ==\n'
check "neon -> its slug" gemini-4-neon "$(fs_agy_model_slug neon)"
check "hydrogen -> its slug" gemini-4-hydrogen "$(fs_agy_model_slug hydrogen)"
check "carbon -> its slug" gemini-4-carbon "$(fs_agy_model_slug carbon)"
check "an unknown value goes through verbatim" some-slug "$(fs_agy_model_slug some-slug)"
check "only neon has a published price" 'null null' \
    "$(printf '%s' "$FS_AGY_PRICES_JSON" | jq -r '[.["gemini-4-hydrogen"], .["gemini-4-carbon"]] | map(tostring) | join(" ")')"
check "Neon's price is \$3 in, \$0.15 cached, \$15 out" '3 0.15 15' \
    "$(printf '%s' "$FS_AGY_PRICES_JSON" | jq -r '.["gemini-4-neon"] | "\(.input) \(.cached_input) \(.output)"')"
check "the Gemini API host is the one pinned egress host" generativelanguage.googleapis.com \
    "${FS_AGY_EGRESS_HOSTS[*]}"

printf '== cost: the measured usage convention ==\n'
# A real agy result: input EXCLUDES cache reads (cache_read > input) and
# output INCLUDES thinking (total = input + output). Neon's price:
# 18691*3 + 29341*0.15 + 1045*15 per million = 0.07614915 -> 0.076149.
cost_ev="$scratch/cost-events.jsonl"

printf '%s\n' '{"event":"init","init":{"model":"gemini-4-neon"}}' \
    '{"event":"result","result":{"status":"SUCCESS","usage":{"input_tokens":18691,"output_tokens":1045,"thinking_tokens":650,"cache_read_tokens":29341,"total_tokens":19736}}}' \
    > "$cost_ev"
check "the measured result costs 0.076149 USD" 0.076149 "$(fs_agy_cost "$cost_ev")"
# The old formula subtracted cache reads from input and went negative here.
printf '%s\n' '{"event":"init","init":{"model":"gemini-4-neon"}}' \
    '{"event":"result","result":{"status":"SUCCESS","usage":{"input_tokens":10,"output_tokens":0,"thinking_tokens":0,"cache_read_tokens":1000000,"total_tokens":10}}}' \
    > "$cost_ev"
check "cache reads larger than input never make a cost negative" 0.15003 "$(fs_agy_cost "$cost_ev")"

printf '== pipeline spec ==\n'
check "the agy tiers rank weakest first" $'agy 1 hydrogen\nagy 2 neon\nagy 3 carbon' \
    "$(python3 "$spec" --models | grep '^agy ')"
out="$(python3 "$spec" cneon-rcarbon)"
contains "a pipeline seats neon on agy" $'harness: agy\n    model: neon' "$out"

printf '== launch flags ==\n'
run_agy success "$cfg" --harness agy --model neon
check "an agy run succeeds" 0 "$run_rc"
if [[ -n "$run_rd" ]]; then
    agy_argv="$(cat "$agy_log")"
    contains "agy runs the neon slug" "--model gemini-4-neon" "$agy_argv"
    contains "agy emits stream-json" "--output-format stream-json" "$agy_argv"
    contains "agy skips permission prompts (the sandbox is the boundary)" \
        "--dangerously-skip-permissions" "$agy_argv"
    contains "the Gemini API-key provider is chosen by session-only settings" \
        '--settings {"modelProvider":"gemini"}' "$agy_argv"
    lacks "no -p: the prompt is stdin, not an argument" " -p" " $agy_argv"
    lacks "no --print either" "--print" "$agy_argv"
    contains "the prompt arrives on stdin" "AGY-BRIEF-SENTINEL-77d1" "$(cat "$agy_stdin")"
    sbx="$(cat "$argv_log")"
    contains "the key rides the harness env file" "--env-file $cfg/agy.env" "$sbx"
    contains "agy's self-update is switched off" \
        "AGY_CLI_DISABLE_AUTO_UPDATE=true" "$(cat "$agy_env")"
    contains "the key reaches agy as GEMINI_API_KEY" \
        "GEMINI_API_KEY=fake-gemini-key-AGY-SENTINEL" "$(cat "$agy_env")"
    # No OAuth, keyring or ADC reaches an agy sandbox.
    lacks "nothing of the operator's ~/.gemini is bound" ".gemini" "$sbx"
    lacks "no gcloud/ADC path is bound" "gcloud" "$sbx"
    lacks "no application_default_credentials in the command" "application_default_credentials" "$sbx"
    lacks "no OAuth credential file in the command" "oauth" "$sbx"
    lacks "no Claude credential is passed to an agy leg" "--claude-credentials" "$sbx"
    lacks "no secret on any command line" "AGY-SENTINEL" "$sbx $agy_argv"
    check "GOOGLE_APPLICATION_CREDENTIALS is not in agy's environment" \
        "GOOGLE_APPLICATION_CREDENTIALS=" "$(grep '^GOOGLE_APPLICATION_CREDENTIALS=' "$agy_env")"
    # Results.
    s="$run_rd/summary.json"
    check "usage_source is agy" agy "$(jq -r .usage_source "$s")"
    check "input tokens" 1000000 "$(jq -r .usage.input_tokens "$s")"
    check "cache read tokens" 400000 "$(jq -r .usage.cache_read_tokens "$s")"
    check "thinking tokens become reasoning tokens" 50000 "$(jq -r .usage.reasoning_output_tokens "$s")"
    check "cost from Neon's price: 1M*3 + 400k*0.15 + 100k*15 per million" 4.56 "$(jq -r "(.cost_usd | tonumber) + 0" "$s")"
    check "no harness error" null "$(jq -r .harness_error "$s")"
    check "the conversation id and turns are recorded" 'conv-1 4 SUCCESS' \
        "$(jq -r '.agy | "\(.conversation_id) \(.num_turns) \(.status)"' "$s")"
else
    no "an agy run leaves a run directory" "$run_out"
fi

printf '== a leg that did not report SUCCESS failed, whatever agy exited ==\n'
for mode in softdeny error canceled; do
    run_agy "$mode" "$cfg" --harness agy --model neon
    check "$mode: the run exits non-zero although agy exited 0" 1 "$run_rc"
    if [[ -n "$run_rd" ]]; then
        s="$run_rd/summary.json"
        check "$mode: exit_code recorded as 1" 1 "$(jq -r .exit_code "$s")"
        case "$mode" in
            softdeny) contains "$mode: the error says there was no result" \
                "without a result" "$(jq -r '.harness_error // ""' "$s")" ;;
            error) contains "$mode: the error carries agy's own message" \
                "agy status ERROR: agent executor error: quota" "$(jq -r '.harness_error // ""' "$s")" ;;
            canceled) contains "$mode: the status is named" \
                "agy status CANCELED" "$(jq -r '.harness_error // ""' "$s")" ;;
        esac
    else
        no "$mode: leaves a run directory" "$run_out"
    fi
done

printf '== models with no published price cost null ==\n'
run_agy success "$cfg" --harness agy --model carbon
if [[ -n "$run_rd" ]]; then
    check "carbon: succeeds with a null cost" 'null 1150000' \
        "$(jq -r '"\(.cost_usd) \(.usage.total_tokens)"' "$run_rd/summary.json")"
else
    no "carbon: leaves a run directory" "$run_out"
fi

printf '== pipelines ==\n'
run_agy success "$cfg" --pipeline cneon
check "an inline pipeline seat on neon launches" 0 "$run_rc"
contains "the pipeline's agy leg got neon's slug" "--model gemini-4-neon" "$(cat "$agy_log")"

printf '== a review leg on agy: the walker accounts for it and a failed one is failed ==\n'
: > "$scratch/agy-commit"
run_agy success "$cfg" --pipeline cneon-rneon
rm -f "$scratch/agy-commit"
if [[ -n "$run_rd" ]]; then
    # The stub writes no verdict, so the review ends in a harness error --
    # but the leg itself ran, was counted, and carried neon's slug.
    check "the review leg ran agy too (two invocations)" 2 "$(wc -l < "$agy_log" | tr -d ' ')"
    check "the review leg's usage and cost were read from its stream" '1150000 4.56' \
        "$(jq -r '.iterations[0] | "\(.review_usage.total_tokens) \((.review_cost_usd | tonumber) + 0)"' "$run_rd/review-loop.json")"
else
    no "a neon review pipeline leaves a run directory" "$run_out"
fi

printf '== an approving agy review with no implement leg succeeds ==\n'
# No implement leg runs here, so the implement leg's (empty) event stream
# must not be read as an agy session that ended without a result.
( cd "$proj" && git checkout -q -b agy-review-ref && echo more >> f \
    && git commit -q -am more && git checkout -q main ) >/dev/null 2>&1
for shape in "--review-only --harness agy --model neon" "--pipeline rneon"; do
    # shellcheck disable=SC2086  # $shape is a fixed word list
    run_agy approve "$cfg" $shape --checkout agy-review-ref
    check "$shape: an approving review exits 0" 0 "$run_rc"
    if [[ -n "$run_rd" ]]; then
        check "$shape: exit_code recorded as 0, no harness error" '0 null' \
            "$(jq -r '"\(.exit_code) \(.harness_error)"' "$run_rd/summary.json")"
    else
        no "$shape: leaves a run directory" "$run_out"
    fi
done

printf '== credentials are refused before the clone ==\n'
forks_count() { find /var/tmp/claude-scratch/forks -maxdepth 1 -name 'claude-fork-sandbox.*' 2>/dev/null | wc -l; }
empty_cfg="$scratch/empty-cfg"; mkdir -p "$empty_cfg"
before="$(forks_count)"
run_agy success "$empty_cfg" --harness agy --model neon
after="$(forks_count)"
check "no agy.env: refused" 1 "$run_rc"
contains "the message names agy.env" "$empty_cfg/agy.env" "$run_out"
check "no run directory was created" "$before" "$after"
: > "$scratch/agy-stdin-probe"
check "agy was never started" "" "$(cat "$agy_log")"

keyless_cfg="$scratch/keyless-cfg"; mkdir -p "$keyless_cfg"
install -m 600 /dev/null "$keyless_cfg/agy.env"
printf '# nothing here\nGEMINI_API_KEY=\n' > "$keyless_cfg/agy.env"
before="$(forks_count)"
run_agy success "$keyless_cfg" --harness agy --model neon
after="$(forks_count)"
check "agy.env without a key: refused" 1 "$run_rc"
contains "the message names agy.env and the key" "agy.env has no GEMINI_API_KEY" "$run_out"
check "no run directory for a keyless agy.env" "$before" "$after"

adc_cfg="$scratch/adc-cfg"; mkdir -p "$adc_cfg"
install -m 600 /dev/null "$adc_cfg/agy.env"
printf 'GEMINI_API_KEY=k\nGOOGLE_APPLICATION_CREDENTIALS=/x/adc.json\n' > "$adc_cfg/agy.env"
before="$(forks_count)"
run_agy success "$adc_cfg" --harness agy --model neon
after="$(forks_count)"
check "agy.env carrying ADC is refused" 1 "$run_rc"
contains "the refusal names the key and the file" "$adc_cfg/agy.env sets 'GOOGLE_APPLICATION_CREDENTIALS'" "$run_out"
check "no run directory for an ADC agy.env" "$before" "$after"

export_cfg="$scratch/export-cfg"; mkdir -p "$export_cfg"
install -m 600 /dev/null "$export_cfg/agy.env"
printf 'export GEMINI_API_KEY=k\n' > "$export_cfg/agy.env"
before="$(forks_count)"
run_agy success "$export_cfg" --harness agy --model neon
after="$(forks_count)"
check "an 'export ' line is refused before the clone" 1 "$run_rc"
contains "the refusal names the export line" "sets 'export GEMINI_API_KEY'" "$run_out"
check "no run directory for an export-style agy.env" "$before" "$after"

base_cfg="$scratch/base-cfg"; mkdir -p "$base_cfg"
install -m 600 /dev/null "$base_cfg/agy.env"
printf 'GEMINI_API_KEY=k\nGOOGLE_GEMINI_BASE_URL=http://127.0.0.1:9/proxy\n' > "$base_cfg/agy.env"
run_agy success "$base_cfg" --harness agy --model neon
check "a base-URL override is allowed" 0 "$run_rc"
contains "GOOGLE_GEMINI_BASE_URL passes through" \
    "GOOGLE_GEMINI_BASE_URL=http://127.0.0.1:9/proxy" "$(cat "$agy_env")"

run_agy success "$cfg" --harness agy
check "agy without a model is refused" 1 "$run_rc"
contains "the refusal says why" "needs --model" "$run_out"

printf '== features agy cannot support are refused ==\n'
run_agy success "$cfg" --harness agy --model neon --k8s
check "--k8s is refused" 1 "$run_rc"
contains "the --k8s refusal says so plainly" "not supported with --k8s" "$run_out"
run_agy success "$cfg" --harness agy --model neon --refresh-at 0.5
check "--refresh-at is refused" 1 "$run_rc"
contains "the --refresh-at refusal names the harness limit" "--refresh-at only works with --harness claude" "$run_out"
run_agy success "$cfg" --harness agy --model neon --session-state "$scratch/state"
check "--session-state is refused" 1 "$run_rc"
for flag in "--network sealed" "--effort high" "--pi-args x" "--claude-args x" "--codex-args x"; do
    # shellcheck disable=SC2086  # the flag and its value are two words on purpose
    run_agy success "$cfg" --harness agy --model neon $flag
    check "$flag is refused" 1 "$run_rc"
done
check "agy never ran for any refused launch" "" "$(cat "$agy_log")"

printf '\n%d ok / %d fail\n' "$pass" "$fail"
(( fail == 0 ))
