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
#   - the real key never enters the sandbox: agy sees a placeholder key and a
#     base URL on the bridged loopback port, its requests reach a stub https
#     upstream through the real per-run key proxy carrying ONLY the real key,
#     and after an implement and a review leg on agy the key string appears
#     nowhere in the run dir, run.sh, any argv, the proxy log, summary.json
#     or the run log;
#   - the proxy is gone, socket and all, after every run, failed ones too; a
#     proxy that dies mid-leg fails the leg promptly with a harness_error
#     that says so;
#   - --network sealed works for agy (the bridge is its only way out), and a
#     backend that cannot carry a pinned bridge is refused before the clone;
#   - a missing or keyless agy.env is refused BEFORE the clone and the message
#     names the file;
#   - under account profiles every agy leg's proxy reads the resolved
#     profile's PROFILE_<name>_AGY_ENV, never the machine-wide agy.env, and
#     a profile with none is refused before anything is created;
#   - effort: review and maintain seats a --pipeline spec compiles run agy at
#     --effort high, code seats at agy's default; --effort reaches an agy
#     code leg and is validated before the clone; a preset's agy-args takes
#     only `--effort <level>`; a preset agy seat may be network: sealed;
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

upstream_pid=""
cleanup() {
    local d
    [[ -n "$upstream_pid" ]] && kill "$upstream_pid" 2>/dev/null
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
REAL_KEY=fake-gemini-key-AGY-SENTINEL

# The stub upstream the proxy talks to: https on loopback with a throwaway
# certificate, trusted through SSL_CERT_FILE so verification stays on. It
# records every request it gets (headers included) as one JSON line.
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=localhost \
    -addext 'subjectAltName=DNS:localhost' \
    -keyout "$scratch/tls.key" -out "$scratch/tls.crt" >/dev/null 2>&1
upstream_log="$scratch/upstream.jsonl"; : > "$upstream_log"
cat > "$scratch/upstream.py" <<'PY'
import http.server, json, ssl, sys
log, portfile, cert, key = sys.argv[1:5]
class H(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def do_POST(self):
        n = int(self.headers.get("Content-Length", "0")); self.rfile.read(n)
        with open(log, "a") as fh:
            fh.write(json.dumps({"path": self.path, "headers":
                {k.lower(): v for k, v in self.headers.items()}}) + "\n")
        body = b"data: {\"candidates\": []}\r\n\r\n"
        self.send_response(200); self.send_header("Content-Length", str(len(body)))
        self.end_headers(); self.wfile.write(body)
srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER); ctx.load_cert_chain(cert, key)
srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
open(portfile, "w").write(str(srv.server_address[1]))
srv.serve_forever()
PY
python3 -I "$scratch/upstream.py" "$upstream_log" "$scratch/upstream-port" \
    "$scratch/tls.crt" "$scratch/tls.key" &
upstream_pid=$!
for _ in {1..100}; do [[ -s "$scratch/upstream-port" ]] && break; sleep .05; done
upstream_port="$(cat "$scratch/upstream-port")"

# The sandbox wrapper: records its argv, then does what the real one does with
# --exec -- run the command in the clone dir with the env file's values and
# nothing else secret -- so the stub agy below really runs. A --bridge is
# handed on as the socket path (STUB_BRIDGE_SOCK), which the stub agy talks
# to directly in place of the in-sandbox loopback relay the real backend
# would stand up.
cat > "$stub/claude-sandboxed" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$argv_log"
args=("\$@"); i=0; bridge=""
while (( i < \${#args[@]} )) && [[ "\${args[\$i]}" != --exec ]]; do
    [[ "\${args[\$i]}" == --bridge ]] && bridge="\${args[\$((i+1))]%=*}"
    i=\$((i+1))
done
i=\$((i+1))
# Like the real wrapper: a clean environment holding the env file's values
# and nothing else secret -- the launcher's own variables do not cross.
envv=()
if [[ "\${args[\$i]}" == --env-file ]]; then
    while IFS= read -r l; do [[ "\$l" =~ ^[A-Z_]+= ]] && envv+=("\$l"); done < "\${args[\$((i+1))]}"
    i=\$((i+2))
fi
cd "\${args[\$i]}" && exec env -i PATH="\$PATH" HOME="\$HOME" STUB_BRIDGE_SOCK="\$bridge" "\${envv[@]}" "\${args[@]:\$((i+1))}"
STUB
cat > "$stub/sandbox-backend-fake-image" <<'STUB'
#!/usr/bin/env bash
if [[ "${1:-}" == "--capabilities" ]]; then printf 'toolchain=image\npinned_bridge=1\n'; fi
exit 0
STUB
# A backend that predates pinned bridges: sealed only.
cat > "$stub/sandbox-backend-fake-old" <<'STUB'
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
# One model call through the bridge, as agy makes it: the key it holds in a
# header AND a query parameter, to the base URL it was given.
call_api() {
    [[ -n "\${STUB_BRIDGE_SOCK:-}" ]] || return 0
    curl -s --max-time 20 --unix-socket "\$STUB_BRIDGE_SOCK" \\
        -H "x-goog-api-key: \$GEMINI_API_KEY" --data '{}' \\
        "\$GOOGLE_GEMINI_BASE_URL/v1beta/models/\$model:streamGenerateContent?alt=sse&key=\$GEMINI_API_KEY" \\
        >> "$scratch/agy-api-replies" 2>&1
}
case "\$(cat "$mode_file")" in
killproxy)
    # The proxy dies mid-leg; agy, left alone, would hang on.
    pkill -KILL -f "serve .*--socket \$STUB_BRIDGE_SOCK" 
    sleep 60
    ;;
success)
    call_api
    # A leg that did work leaves a commit, so a review step has a range.
    [[ -e "$scratch/agy-commit" ]] && git -c user.name=agy -c user.email=agy@example.invalid \\
        commit -q --allow-empty -m "agy: work \$RANDOM"
    echo '{"event":"step_update","step_update":{"step_index":1,"state":"DONE"}}'
    echo '{"event":"result","result":{"conversation_id":"conv-1","status":"SUCCESS","response":"done","error":"","duration_seconds":3,"num_turns":4,"usage":{"input_tokens":1000000,"output_tokens":100000,"thinking_tokens":50000,"cache_read_tokens":400000,"total_tokens":1150000},"finished_reason":"stop"}}'
    ;;
approve)
    # A review leg that approves: the verdict file, then a SUCCESS result.
    call_api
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
printf 'GEMINI_API_KEY=%s\nGOOGLE_GEMINI_BASE_URL=https://localhost:%s\n' \
    "$REAL_KEY" "$upstream_port" > "$cfg/agy.env"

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
    : > "$upstream_log"; : > "$scratch/agy-api-replies"
    run_out="$(HOME="$launcher_home" PATH="$stub:$PATH" FORK_SANDBOX_CONFIG_DIR="$cdir" \
        FORK_SANDBOX_BACKEND="${AGY_TEST_BACKEND:-fake-image}" SSL_CERT_FILE="$scratch/tls.crt" \
        GOOGLE_APPLICATION_CREDENTIALS="$launcher_home/.config/gcloud/application_default_credentials.json" \
        timeout 90 "$launcher" --foreground "$@" "$proj" "$handoff" 2>&1)"
    run_rc=$?
    run_rd="$(printf '%s\n' "$run_out" | sed -n 's/^  run dir:  *//p' | head -1)"
    [[ -n "$run_rd" ]] && tmpdirs+=("$run_rd")
    return 0
}

# proxy_gone <run dir>: "gone" when no key proxy for that run is running and
# its socket is gone too; otherwise what is left.
proxy_gone() {
    local left=""
    pgrep -f "serve .*--socket $1/agy-proxy/proxy.sock" >/dev/null && left+="process "
    [[ -e "$1/agy-proxy/proxy.sock" ]] && left+="socket "
    printf '%s' "${left:-gone}"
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
# A leg run with --effort may name the suffixed model; it costs the tier's.
printf '%s\n' '{"event":"init","init":{"model":"gemini-4-neon-high"}}' \
    '{"event":"result","result":{"status":"SUCCESS","usage":{"input_tokens":18691,"output_tokens":1045,"thinking_tokens":650,"cache_read_tokens":29341,"total_tokens":19736}}}' \
    > "$cost_ev"
check "an effort-suffixed neon model costs neon's price" 0.076149 "$(fs_agy_cost "$cost_ev")"
printf '%s\n' '{"event":"init","init":{"model":"gemini-4-carbon-high"}}' \
    '{"event":"result","result":{"status":"SUCCESS","usage":{"input_tokens":10,"output_tokens":0,"thinking_tokens":0,"cache_read_tokens":0,"total_tokens":10}}}' \
    > "$cost_ev"
check "an effort-suffixed unpriced model still costs null" "" "$(fs_agy_cost "$cost_ev")"

printf '== pipeline spec ==\n'
check "the agy tiers rank weakest first" $'agy 1 hydrogen\nagy 2 neon\nagy 3 carbon' \
    "$(python3 "$spec" --models | grep '^agy ')"
out="$(python3 "$spec" cneon-rcarbon)"
contains "a pipeline seats neon on agy" $'harness: agy\n    model: neon' "$out"
out="$(python3 "$spec" phydrogen-cneon-rcarbon-mneon)"
contains "the agy reviewer runs at high effort" \
    $'  reviewer:\n    harness: agy\n    model: carbon\n    agy-args: --effort high' "$out"
contains "the agy maintainer runs at high effort" \
    $'  maintainer:\n    harness: agy\n    model: neon\n    agy-args: --effort high' "$out"
check "the agy code and plan seats carry no arguments" 2 "$(grep -c 'agy-args' <<<"$out")"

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
    contains "the sandbox gets the run's generated env file" "--env-file $run_rd/agy-sandbox.env" "$sbx"
    lacks "the operator's agy.env is not handed to the sandbox" "$cfg/agy.env" "$sbx"
    check "the generated env file is mode 0600" 600 "$(stat -c %a "$run_rd/agy-sandbox.env")"
    check "the generated env file holds exactly the placeholder and the bridged URL" \
        "GEMINI_API_KEY=$FS_AGY_PLACEHOLDER_KEY GOOGLE_GEMINI_BASE_URL=http://127.0.0.1:$FS_AGY_BRIDGE_PORT" \
        "$(tr '\n' ' ' < "$run_rd/agy-sandbox.env" | sed 's/ $//')"
    contains "the proxy socket is bridged to the loopback port" \
        "--bridge $run_rd/agy-proxy/proxy.sock=$FS_AGY_BRIDGE_PORT" "$sbx"
    lacks "pinned is the default: no --seal-egress" "--seal-egress" "$sbx"
    contains "agy's self-update is switched off" \
        "AGY_CLI_DISABLE_AUTO_UPDATE=true" "$(cat "$agy_env")"
    check "agy sees the placeholder key, not the real one" \
        "GEMINI_API_KEY=$FS_AGY_PLACEHOLDER_KEY" "$(grep '^GEMINI_API_KEY=' "$agy_env")"
    check "agy's base URL is the loopback bridge" \
        "GOOGLE_GEMINI_BASE_URL=http://127.0.0.1:$FS_AGY_BRIDGE_PORT" "$(grep '^GOOGLE_GEMINI_BASE_URL=' "$agy_env")"
    # The call agy made through the bridge reached the stub upstream, with
    # ONLY the real key: the placeholder, sent as header and query, did not.
    up="$(tail -1 "$upstream_log")"
    check "agy's request reached upstream through the proxy" \
        "/v1beta/models/gemini-4-neon:streamGenerateContent?alt=sse" "$(jq -r .path <<<"$up")"
    check "upstream got the real key" "$REAL_KEY" "$(jq -r '.headers["x-goog-api-key"]' <<<"$up")"
    lacks "upstream never saw the placeholder" "$FS_AGY_PLACEHOLDER_KEY" "$(cat "$upstream_log")"
    contains "agy got upstream's answer" "candidates" "$(cat "$scratch/agy-api-replies")"
    contains "the proxy log names the call" "POST /v1beta/models/gemini-4-neon:streamGenerateContent 200" \
        "$(cat "$run_rd/agy-proxy.log")"
    check "the proxy is gone after the run" gone "$(proxy_gone "$run_rd")"
    # No OAuth, keyring or ADC reaches an agy sandbox.
    lacks "nothing of the operator's ~/.gemini is bound" ".gemini" "$sbx"
    lacks "no gcloud/ADC path is bound" "gcloud" "$sbx"
    lacks "no application_default_credentials in the command" "application_default_credentials" "$sbx"
    lacks "no OAuth credential file in the command" "oauth" "$sbx"
    lacks "no Claude credential is passed to an agy leg" "--claude-credentials" "$sbx"
    lacks "no secret on any command line" "AGY-SENTINEL" "$sbx $agy_argv"
    lacks "run.sh does not hold the key" "AGY-SENTINEL" "$(cat "$run_rd/run.sh")"
    contains "the launcher says the sandbox holds only a placeholder key" \
        "only a fixed placeholder Gemini key" "$run_out"
    contains "...and where the real key is" "The real key stays on this host" "$run_out"
    lacks "...and never that it carries no tokens" "no API tokens" "$run_out"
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
        check "$mode: the proxy is gone after a failed leg" gone "$(proxy_gone "$run_rd")"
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
    lacks "the code leg runs at agy's default effort" "--effort" "$(sed -n 1p "$agy_log")"
    contains "the review leg runs at --effort high" "--effort high" "$(sed -n 2p "$agy_log")"
    check "the review leg's usage and cost were read from its stream" '1150000 4.56' \
        "$(jq -r '.iterations[0] | "\(.review_usage.total_tokens) \((.review_cost_usd | tonumber) + 0)"' "$run_rd/review-loop.json")"
    # One proxy served both legs: both calls reached upstream with the key.
    check "both legs' calls went through the one proxy" 2 \
        "$(grep -c 'streamGenerateContent 200' "$run_rd/agy-proxy.log")"
    check "the proxy was started once for the run" 1 "$(grep -c listening "$run_rd/agy-proxy.log")"
    check "the proxy is gone after the run" gone "$(proxy_gone "$run_rd")"
    # Acceptance: after an implement leg and a review leg on agy, the real
    # key appears nowhere but in agy.env itself (and in what the stub
    # upstream recorded receiving, which is the point).
    leaks="$(grep -rl -- "$REAL_KEY" "$run_rd" "$launcher_home" "$argv_log" "$agy_log" \
        "$agy_env" "$agy_stdin" "$scratch/agy-api-replies" 2>/dev/null)"
    check "the real key is nowhere in the run dir, run log, argv or sandbox env" "" "$leaks"
    check "...and that grep does find the key where it is (agy.env)" "$cfg/agy.env" \
        "$(grep -rl -- "$REAL_KEY" "$cfg")"
    check "the run log was written (so the grep above covered it)" 1 \
        "$(find "$launcher_home/.claude" -name 'sandbox-runs.jsonl' 2>/dev/null | wc -l | tr -d ' ')"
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

printf '== effort ==\n'
forks_count() { find /var/tmp/claude-scratch/forks -maxdepth 1 -name 'claude-fork-sandbox.*' 2>/dev/null | wc -l; }
: > "$scratch/agy-commit"
run_agy success "$cfg" --pipeline cneon-mneon
rm -f "$scratch/agy-commit"
check "a neon maintain pipeline ran agy twice" 2 "$(wc -l < "$agy_log" | tr -d ' ')"
lacks "...its code leg at agy's default effort" "--effort" "$(sed -n 1p "$agy_log")"
contains "...its maintain leg at --effort high" "--effort high" "$(sed -n 2p "$agy_log")"
run_agy success "$cfg" --harness agy --model neon --effort max
check "--effort max on an agy run succeeds" 0 "$run_rc"
contains "--effort max reaches agy beside the bare slug" \
    "--model gemini-4-neon --output-format stream-json --dangerously-skip-permissions --effort max" \
    "$(cat "$agy_log")"
before="$(forks_count)"
run_agy success "$cfg" --harness agy --model neon --effort bogus
check "--effort bogus is refused" 1 "$run_rc"
contains "...naming the levels" "--effort must be one of" "$run_out"
check "...before the clone" "$before" "$(forks_count)"
check "...and agy never ran" "" "$(cat "$agy_log")"

presets="$cfg/presets"; mkdir -p "$presets"
cat > "$presets/agy-effort.yaml" <<'EOF'
agents:
  coder:
    harness: agy
    model: neon
    agy-args: --effort low
pipeline:
  - action: code
    agent: coder
EOF
run_agy success "$cfg" --preset agy-effort
check "a preset agy seat with agy-args runs" 0 "$run_rc"
contains "...and its --effort reaches agy" "--effort low" "$(cat "$agy_log")"
run_agy success "$cfg" --preset agy-effort --effort xhigh
contains "--effort overrides the code seat's agy-args" "--effort xhigh" "$(cat "$agy_log")"
lacks "...replacing it, not adding a second" "--effort low" "$(cat "$agy_log")"
for bad_args in "--remote-agent" "--model x" "--log-file /x" "--effort high --add-dir /" \
        "--effort bogus" "--effort"; do
    cat > "$presets/agy-bad.yaml" <<EOF
agents:
  coder:
    harness: agy
    model: neon
    agy-args: $bad_args
pipeline:
  - action: code
    agent: coder
EOF
    before="$(forks_count)"
    run_agy success "$cfg" --preset agy-bad
    check "agy-args '$bad_args' is refused" 1 "$run_rc"
    case "$bad_args" in
        "--effort high "*) contains "...naming the token" "not '--add-dir'" "$run_out" ;;
        --effort*) contains "...naming what is wrong" "agents.coder.agy-args: agy-args '--effort' takes one of" "$run_out" ;;
        *) contains "...naming the token" "not '${bad_args%% *}'" "$run_out" ;;
    esac
    check "...before the clone" "$before" "$(forks_count)"
done
check "agy never ran for a refused agy-args" "" "$(cat "$agy_log")"
cat > "$presets/agy-cross.yaml" <<'EOF'
agents:
  coder:
    harness: claude
    agy-args: --effort high
pipeline:
  - action: code
    agent: coder
EOF
run_agy success "$cfg" --preset agy-cross
check "agy-args on a claude seat is refused" 1 "$run_rc"
contains "...saying claude never starts agy" "agy-args passes flags to agy" "$run_out"

printf '== a preset agy seat may be sealed ==\n'
cat > "$presets/agy-sealed.yaml" <<'EOF'
agents:
  coder:
    harness: agy
    model: neon
    network: sealed
pipeline:
  - action: code
    agent: coder
EOF
AGY_TEST_BACKEND=fake-old run_agy success "$cfg" --preset agy-sealed
check "a sealed preset agy seat runs" 0 "$run_rc"
contains "...sealed" "--seal-egress" "$(cat "$argv_log")"
contains "...through the bridge" "--bridge $run_rd/agy-proxy/proxy.sock=" "$(cat "$argv_log")"
check "...and reaches upstream with the real key" "$REAL_KEY" \
    "$(tail -1 "$upstream_log" | jq -r '.headers["x-goog-api-key"]')"

printf '== credentials are refused before the clone ==\n'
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
before="$(forks_count)"
run_agy success "$base_cfg" --harness agy --model neon
after="$(forks_count)"
check "a non-https base URL (the proxy's upstream) is refused" 1 "$run_rc"
contains "the refusal says it must be https" "must be https" "$run_out"
check "no run directory for an http upstream" "$before" "$after"
# $cfg itself sets an https upstream (the stub); the launch-flags checks
# above show the sandbox still sees only the loopback bridge.

loose_cfg="$scratch/loose-cfg"; mkdir -p "$loose_cfg"
printf 'GEMINI_API_KEY=k\n' > "$loose_cfg/agy.env"; chmod 644 "$loose_cfg/agy.env"
before="$(forks_count)"
run_agy success "$loose_cfg" --harness agy --model neon
after="$(forks_count)"
check "a world-readable agy.env is refused" 1 "$run_rc"
contains "the refusal says 0600" "mode 0600" "$run_out"
check "no run directory for a loose agy.env" "$before" "$after"

printf '== account profiles: agy legs follow the profile ==\n'
# docs/account-profiles.md. Profile resolution must not see whatever
# Claude Code session runs this suite: no session tier here.
saved_claudecode="${CLAUDECODE-}"; saved_cc_sid="${CLAUDE_CODE_SESSION_ID-}"
unset CLAUDECODE CLAUDE_CODE_SESSION_ID
PROFILE_KEY=fake-gemini-key-PROFILE-SENTINEL
prof_cfg="$scratch/prof-cfg"; mkdir -p "$prof_cfg"
# The machine-wide agy.env stays, carrying the OTHER key: a leg that still
# read it would reach upstream with $REAL_KEY.
cp -p "$cfg/agy.env" "$prof_cfg/agy.env"
printf '{"claudeAiOauth":{"accessToken":"fixture"}}\n' > "$prof_cfg/alpha.json"
printf '{"claudeAiOauth":{"accessToken":"fixture"}}\n' > "$prof_cfg/beta.json"
install -m 600 /dev/null "$prof_cfg/agy-alpha.env"
printf 'GEMINI_API_KEY=%s\nGOOGLE_GEMINI_BASE_URL=https://localhost:%s\n' \
    "$PROFILE_KEY" "$upstream_port" > "$prof_cfg/agy-alpha.env"
write_profiles() {
    {
        printf 'PROFILE_alpha_CLAUDE_POOL=%s\n' "$prof_cfg/alpha.json"
        printf 'PROFILE_alpha_AGY_ENV=%s\n' "$prof_cfg/agy-alpha.env"
        printf 'PROFILE_beta_CLAUDE_POOL=%s\n' "$prof_cfg/beta.json"
        [[ -z "${1:-}" ]] || printf 'DEFAULT_PROFILE=%s\n' "$1"
    } > "$prof_cfg/profiles.env"
}

write_profiles alpha
run_agy success "$prof_cfg" --harness agy --model neon
check "an agy run under a profile with AGY_ENV succeeds" 0 "$run_rc"
if [[ -n "$run_rd" ]]; then
    contains "the run's proxy is pointed at the profile's key file" \
        "agy_env_src=$prof_cfg/agy-alpha.env" "$(cat "$run_rd/run.sh")"
    check "...and upstream gets the profile's key" "$PROFILE_KEY" \
        "$(tail -1 "$upstream_log" | jq -r '.headers["x-goog-api-key"]')"
    lacks "...never the machine-wide agy.env's" "$REAL_KEY" "$(cat "$upstream_log")"
    contains "a pure agy run records the resolved profile" "account_profile=alpha" \
        "$(cat "$run_rd/run.env")"
    lacks "the profile's key file is not handed to the sandbox" "agy-alpha.env" "$(cat "$argv_log")"
else
    no "an agy run under a profile with AGY_ENV leaves a run directory" "$run_out"
fi

write_profiles beta
for shape in "--harness agy --model neon" \
    "--harness claude --review-loop 1 --review-harness agy --review-model neon"; do
    : > "$agy_log"
    before="$(forks_count)"
    # shellcheck disable=SC2086 # $shape is a deliberate word list
    run_agy success "$prof_cfg" $shape
    after="$(forks_count)"
    check "$shape under a profile with no AGY_ENV: refused" 1 "$run_rc"
    contains "$shape: the refusal names the profile" "'beta' (chosen by default) has no agy key file" "$run_out"
    check "$shape: no run directory" "$before" "$after"
    check "$shape: agy never ran" "" "$(cat "$agy_log")"
done

write_profiles
before="$(forks_count)"
run_agy success "$prof_cfg" --harness agy --model neon
after="$(forks_count)"
check "a pure agy run with no way to choose a profile is refused" 1 "$run_rc"
contains "...as a pure codex run would be" "no DEFAULT_PROFILE" "$run_out"
check "...before any run directory" "$before" "$after"

write_profiles alpha
rm -f "$prof_cfg/agy-alpha.env"
before="$(forks_count)"
run_agy success "$prof_cfg" --harness agy --model neon
after="$(forks_count)"
check "a profile's missing AGY_ENV file is refused" 1 "$run_rc"
contains "...naming the file" "$prof_cfg/agy-alpha.env not found" "$run_out"
check "...before any run directory" "$before" "$after"

run_agy success "$cfg" --harness agy --model neon
if [[ -n "$run_rd" ]]; then
    contains "with no profiles.env the proxy still reads the machine-wide agy.env" \
        "agy_env_src=$cfg/agy.env" "$(cat "$run_rd/run.sh")"
else
    no "a no-profiles agy run leaves a run directory" "$run_out"
fi
[[ -n "$saved_claudecode" ]] && export CLAUDECODE="$saved_claudecode"
[[ -n "$saved_cc_sid" ]] && export CLAUDE_CODE_SESSION_ID="$saved_cc_sid"

printf '== --sandbox-args --unpin-egress is refused for any agy seat ==\n'
# The real claude-sandboxed refuses --bridge beside --unpin-egress (the
# stub does not), so without this check every agy leg would die after the
# clone. It must hold for an agy review seat behind a non-agy implement too.
for shape in "--harness agy --model neon" "--harness claude --review-loop 1 --review-harness agy --review-model neon"; do
    : > "$agy_log"
    before="$(forks_count)"
    # shellcheck disable=SC2086 # $shape is a deliberate word list
    run_agy success "$cfg" $shape --sandbox-args --unpin-egress
    after="$(forks_count)"
    check "$shape --unpin-egress: refused" 1 "$run_rc"
    contains "$shape: the refusal names the flag and agy" \
        "--unpin-egress cannot be used with an agy seat" "$run_out"
    check "$shape: no run directory" "$before" "$after"
    check "$shape: agy never ran" "" "$(cat "$agy_log")"
done

printf '== a backend that cannot carry a pinned bridge ==\n'
before="$(forks_count)"
AGY_TEST_BACKEND=fake-old run_agy success "$cfg" --harness agy --model neon
after="$(forks_count)"
check "pinned agy on such a backend is refused" 1 "$run_rc"
contains "the refusal names the capability" "pinned_bridge=1" "$run_out"
check "no run directory for it" "$before" "$after"
check "agy never ran on it" "" "$(cat "$agy_log")"

printf '== --network sealed: the bridge is the only way out ==\n'
for be in fake-image fake-old; do
    AGY_TEST_BACKEND=$be run_agy success "$cfg" --harness agy --model neon --network sealed
    check "sealed agy on $be succeeds" 0 "$run_rc"
    contains "sealed agy on $be is sealed" "--seal-egress" "$(cat "$argv_log")"
    contains "the launcher says the bridge is a sealed leg's only way out" \
        "its only way out" "$run_out"
    contains "sealed agy on $be still bridges the proxy" "--bridge $run_rd/agy-proxy/proxy.sock=" "$(cat "$argv_log")"
    check "sealed agy on $be reached upstream with the real key" "$REAL_KEY" \
        "$(tail -1 "$upstream_log" | jq -r '.headers["x-goog-api-key"]')"
done

printf '== the proxy dies mid-leg ==\n'
start="$(date +%s)"
run_agy killproxy "$cfg" --harness agy --model neon
took=$(( $(date +%s) - start ))
check "the leg fails" 1 "$run_rc"
if (( took < 45 )); then ok "...promptly, not after agy's own wait (${took}s)"; else no "...promptly" "${took}s"; fi
if [[ -n "$run_rd" ]]; then
    contains "...with a harness_error that names the proxy" "key proxy stopped answering" \
        "$(jq -r '.harness_error // ""' "$run_rd/summary.json")"
    check "...and nothing of the proxy is left" gone "$(proxy_gone "$run_rd")"
else
    no "a proxy-death run leaves a run directory" "$run_out"
fi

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
for flag in "--pi-args x" "--claude-args x" "--codex-args x"; do
    # shellcheck disable=SC2086  # the flag and its value are two words on purpose
    run_agy success "$cfg" --harness agy --model neon $flag
    check "$flag is refused" 1 "$run_rc"
done
check "agy never ran for any refused launch" "" "$(cat "$agy_log")"

printf '\n%d ok / %d fail\n' "$pass" "$fail"
(( fail == 0 ))
