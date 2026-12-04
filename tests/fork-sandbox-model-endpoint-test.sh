#!/usr/bin/env bash
# fork-sandbox-model-endpoint-test.sh -- --model-endpoint <url> on a local
# sealed pi run: every leg hands agent-sandboxed the URL as its own
# --endpoint, model.env's MODEL_ENDPOINT is not used, summary.json and the
# run-log row record the endpoint as model_endpoint, and anything other
# than an all-sealed-pi local run is refused before anything is created.
#
# Usage: tests/fork-sandbox-model-endpoint-test.sh
#
# Seams, borrowed from tests/fork-sandbox-resume-test.sh: a stub
# agent-sandboxed on PATH records its argv and prints the banner the real
# one prints (naming the endpoint it would use: --endpoint, else
# model.env), and an image-toolchain fake backend skips the host pi probe.
# The stub commits once in the clone, so a review leg has something to
# review. No sandbox is built, no model is reached, no network is used.
#
# This lives in tests/ rather than scripts/tests/ on purpose: install.sh
# iterates scripts/* and runs `sed -n 2p` on each entry to build the
# Utilities table, and a directory there makes that read fail under `set -e`.

set -uo pipefail

export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null

repo_dir="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
launcher="$repo_dir/scripts/fork-sandbox.sh"
export FORK_SANDBOX_RUN_SOURCE=test

pass=0; fail=0; tmpdirs=()
cleanup() { local d; for d in "${tmpdirs[@]-}"; do [[ -n "$d" && -e "$d" ]] && rm -rf -- "$d"; done; }
trap cleanup EXIT
ok() { printf '  ok    %s\n' "$1"; pass=$((pass + 1)); }
no() { printf '  FAIL  %s\n' "$1"; [[ -n "${2:-}" ]] && printf '        %s\n' "$2"; fail=$((fail + 1)); }
check() {
    if [[ "$2" == "$3" ]]; then ok "$1"; else no "$1" "expected '$2', got '$3'"; fi
}
contains() {
    if [[ "$3" == *"$2"* ]]; then ok "$1"; else no "$1" "no '$2' in: $3"; fi
}
lacks() {
    if [[ "$3" != *"$2"* ]]; then ok "$1"; else no "$1" "unexpected '$2' in: $3"; fi
}

ep_a="http://model-a.invalid:8001/v1"
ep_b="http://model-b.invalid:8002/v1"

scratch=/var/tmp/claude-scratch
mkdir -p "$scratch/forks"
work="$(mktemp -d "$scratch/fs-model-endpoint-test.XXXXXX")"; tmpdirs+=("$work")
export FORK_SANDBOX_BY_SESSION_DIR="$work/by-session"
home="$work/home"; stub_bin="$work/bin"; cfg="$work/config"
mkdir -p "$home/src" "$home/.claude/skills/commit-then-review" \
    "$home/.claude/skills/code-review-portable" "$stub_bin" "$cfg/presets"
printf 'MODEL_ENDPOINT=%s\n' "$ep_b" > "$cfg/model.env"
handoff="$scratch/fs-model-endpoint-handoff-$$.md"; tmpdirs+=("$handoff")
printf 'do the task\n' > "$handoff"

new_project() {
    local d
    d="$(mktemp -d "$home/src/proj.XXXXXX")"
    git -C "$d" init -q
    git -C "$d" -c user.name=Test -c user.email=test@fork-sandbox.invalid \
        commit --allow-empty -qm init
    printf '%s' "$d"
}

# Records one argv block per call; the first call commits in the clone (the
# one argument that is a git work tree under the forks scratch root), so the
# review loop runs a review leg instead of skipping it.
cat > "$stub_bin/agent-sandboxed" <<'STUB'
#!/usr/bin/env bash
cat >/dev/null
{ printf '%s\n' "$@"; printf -- '--- end of argv ---\n'; } >> "$FAKE_ARGV_FILE"
ep=""
for ((i = 1; i <= $#; i++)); do
    a="${!i}"
    if [[ "$a" == --endpoint ]]; then j=$((i + 1)); ep="${!j}"; fi
    if [[ ! -e "$FAKE_ARGV_FILE.committed" && "$a" == /var/tmp/claude-scratch/forks/*/clone/* \
        && -d "$a/.git" ]]; then
        printf 'x\n' > "$a/work.txt"
        git -C "$a" add work.txt
        git -C "$a" -c user.name=Test -c user.email=test@fork-sandbox.invalid \
            commit -qm work
        : > "$FAKE_ARGV_FILE.committed"
    fi
done
if [[ -z "$ep" && -f "$FORK_SANDBOX_CONFIG_DIR/model.env" ]]; then
    ep="$(sed -n 's/^MODEL_ENDPOINT=//p' "$FORK_SANDBOX_CONFIG_DIR/model.env")"
fi
echo "agent-sandboxed: pi against fixture-model at ${ep%/} (4096 token context)" >&2
exit 0
STUB
cat > "$stub_bin/sandbox-backend-fake-image" <<'STUB'
#!/usr/bin/env bash
[[ "${1:-}" == --capabilities ]] && { printf 'toolchain=image\n'; exit 0; }
exit 0
STUB
chmod +x "$stub_bin/agent-sandboxed" "$stub_bin/sandbox-backend-fake-image"

# One real (stubbed) run. Sets RD (the run dir, empty on failure), OUT, RC
# and ARGV (the argv record). This checkout's scripts/ follows the stubs on
# PATH so the run-log row comes from this checkout's sandbox-run-log.py.
launch() {
    local config="$1"; shift
    ARGV="$(mktemp "$work/argv.XXXXXX")"; rm -f "$ARGV"
    OUT="$(HOME="$home" PATH="$stub_bin:$repo_dir/scripts:$PATH" \
        FAKE_ARGV_FILE="$ARGV" FORK_SANDBOX_CONFIG_DIR="$config" \
        FORK_SANDBOX_BACKEND=fake-image \
        timeout 120 "$launcher" --foreground "$@" "$(new_project)" "$handoff" 2>&1)"
    RC=$?
    RD="$(printf '%s\n' "$OUT" | sed -n 's/^  run dir:  *//p' | head -1)"
    [[ -n "$RD" ]] && tmpdirs+=("$RD")
    return 0
}
# How many recorded agent-sandboxed calls carry "--endpoint <url>".
calls_with_endpoint() {
    awk -v v="$1" 'prev == "--endpoint" && $0 == v { n++ } { prev = $0 } END { print n + 0 }' "$ARGV"
}
calls() { grep -c -- '^--- end of argv ---$' "$ARGV" 2>/dev/null || echo 0; }
run_log_row() {
    jq -c --arg rd "$(basename "$1")" 'select(.event == "run_end" and .run_id == $rd)' \
        "$home/.claude/sandbox-runs.jsonl" 2>/dev/null | tail -1
}

printf '== the flag reaches every leg, and is what gets recorded ==\n'
launch "$cfg" --harness pi --network sealed --review-loop 1 --model-endpoint "$ep_a"
if [[ "$RC" != 0 || -z "$RD" ]]; then
    no "a sealed pi run with --model-endpoint and a review loop completes" "rc=$RC: $OUT"
else
    ok "a sealed pi run with --model-endpoint and a review loop completes"
    n="$(calls)"
    if (( n >= 2 )); then ok "the code leg and a review leg both ran ($n calls)"
    else no "the code leg and a review leg both ran" "calls=$n: $OUT"; fi
    check "every agent-sandboxed call carries --endpoint $ep_a" "$n" "$(calls_with_endpoint "$ep_a")"
    lacks "model.env's endpoint is never handed to agent-sandboxed" "$ep_b" "$(cat "$ARGV")"
    contains "run.sh's code leg command carries the endpoint" "--endpoint $ep_a" \
        "$(grep '^sandbox_cmd=' "$RD/run.sh")"
    contains "run.sh's review leg command carries the endpoint" "--endpoint $ep_a" \
        "$(grep '^review_sandbox_cmd=' "$RD/run.sh")"
    check "summary.json records the flag's endpoint" "$ep_a" \
        "$(jq -r '.model_endpoint' "$RD/summary.json" 2>/dev/null)"
    check "the run-log row records the flag's endpoint" "$ep_a" \
        "$(run_log_row "$RD" | jq -r '.model_endpoint' 2>/dev/null)"
fi

printf '\n== without model.env, the flag is the endpoint ==\n'
cfg_none="$work/config-none"; mkdir -p "$cfg_none"
launch "$cfg_none" --harness pi --network sealed --model-endpoint "$ep_a"
if [[ "$RC" != 0 || -z "$RD" ]]; then
    no "a sealed pi run with --model-endpoint needs no model.env" "rc=$RC: $OUT"
else
    ok "a sealed pi run with --model-endpoint needs no model.env"
    check "summary.json records it" "$ep_a" "$(jq -r '.model_endpoint' "$RD/summary.json")"
fi

printf '\n== without the flag, nothing changes but the record ==\n'
launch "$cfg" --harness pi --network sealed --review-loop 1
if [[ "$RC" != 0 || -z "$RD" ]]; then
    no "a sealed pi run without the flag completes" "rc=$RC: $OUT"
else
    ok "a sealed pi run without the flag completes"
    check "no agent-sandboxed call carries --endpoint" "0" \
        "$(grep -c -- '^--endpoint$' "$ARGV")"
    lacks "run.sh's code leg command has no --endpoint" "--endpoint" \
        "$(grep '^sandbox_cmd=' "$RD/run.sh")"
    check "summary.json records model.env's endpoint, as agent-sandboxed reported it" "$ep_b" \
        "$(jq -r '.model_endpoint' "$RD/summary.json")"
    check "the run-log row records model.env's endpoint" "$ep_b" \
        "$(run_log_row "$RD" | jq -r '.model_endpoint')"
fi
dry() {
    HOME="$home" FORK_SANDBOX_CONFIG_DIR="$cfg" "$launcher" --dry-run "$@" \
        "$(new_project)" "$handoff" 2>&1
}
lacks "--dry-run without the flag prints no model_endpoint line" "model_endpoint=" \
    "$(dry --harness pi --network sealed)"
contains "--dry-run with the flag prints it" "model_endpoint=$ep_a" \
    "$(dry --harness pi --network sealed --model-endpoint "$ep_a")"
contains "the pi-local alias is a sealed pi run too" "model_endpoint=$ep_a" \
    "$(dry --harness pi-local --model-endpoint "$ep_a")"

printf '\n== refused before anything is created ==\n'
# Each refusal is a real (not --dry-run) launch: it must fail with the
# flag's own reason, and agent-sandboxed must never have been called.
refused() {
    local label="$1" want="$2"; shift 2
    launch "$cfg" "$@"
    if [[ "$RC" != 0 && "$OUT" == *"$want"* && ! -e "$ARGV" && -z "$RD" ]]; then
        ok "$label"
    else
        no "$label" "rc=$RC run_dir=$RD: $OUT"
    fi
}
seats="--model-endpoint needs every seat to be pi with --network sealed"
refused "refused with --k8s" "--model-endpoint applies to a local sealed pi run only" \
    --k8s --model-endpoint "$ep_a"
refused "refused on a networked pi run" "$seats" \
    --harness pi --model vendor/model --model-endpoint "$ep_a"
refused "refused on a claude code seat" "$seats" \
    --harness claude --model-endpoint "$ep_a"
refused "refused when a sealed pi run has a claude review seat" "the review seat (claude" \
    --harness pi --network sealed --review-loop 1 --review-harness claude \
    --model-endpoint "$ep_a"
refused "refused when a sealed pi run has a networked pi maintainer seat" "the maintainer seat (pi, network pinned)" \
    --harness pi --network sealed --maintainer-loop 1 --maintainer-harness pi \
    --maintainer-model vendor/model --model-endpoint "$ep_a"
url="--model-endpoint takes an absolute http:// or https:// URL with a host"
for bad in model-a.invalid:8001/v1 ftp://model-a.invalid/v1 http:// "http:///v1" \
    "http://model-a.invalid:8001/v1 x" "/v1"; do
    refused "refused with the non-URL value '$bad'" "$url" \
        --harness pi --network sealed --model-endpoint "$bad"
done
refused "refused with a value carrying a quote" "single quote" \
    --harness pi --network sealed --model-endpoint "http://model-a.invalid/v1'x"
ok_https="$(dry --harness pi --network sealed --model-endpoint https://model-a.invalid/v1)"
contains "an https:// URL is accepted" "model_endpoint=https://model-a.invalid/v1" "$ok_https"

# A preset whose seats mix is refused as a whole; one whose every seat is
# sealed pi is accepted.
cat > "$cfg/presets/sealed-mixed.yaml" <<'EOF'
agents:
  local:
    harness: pi
    network: sealed
  vendor:
    harness: claude
    model: sonnet
pipeline:
  - action: code
    agent: local
  - action: review
    repeat: 1
    agent: vendor
EOF
cat > "$cfg/presets/sealed-all.yaml" <<'EOF'
agents:
  local:
    harness: pi
    network: sealed
pipeline:
  - action: code
    agent: local
  - action: review
    repeat: 1
    agent: local
EOF
# Two code steps is not a legacy-shaped preset: it takes the composed
# pipeline's own per-step seat resolution, which the check must cover too.
cat > "$cfg/presets/sealed-composed-mixed.yaml" <<'EOF'
agents:
  local:
    harness: pi
    network: sealed
  vendor:
    harness: claude
    model: sonnet
pipeline:
  - action: code
    agent: local
  - action: code
    agent: vendor
EOF
out="$(dry --preset sealed-composed-mixed --model-endpoint "$ep_a")"; rc=$?
if [[ "$rc" != 0 && "$out" == *"the step 2 (claude"* ]]; then
    ok "a composed pipeline mixing a sealed pi step with a claude step is refused"
else
    no "a composed pipeline mixing a sealed pi step with a claude step is refused" "rc=$rc: $out"
fi
out="$(dry --preset sealed-mixed --model-endpoint "$ep_a")"; rc=$?
if [[ "$rc" != 0 && "$out" == *"$seats"* ]]; then
    ok "a preset mixing a sealed pi seat with a claude seat is refused"
else
    no "a preset mixing a sealed pi seat with a claude seat is refused" "rc=$rc: $out"
fi
contains "a preset whose every seat is sealed pi is accepted" "model_endpoint=$ep_a" \
    "$(dry --preset sealed-all --model-endpoint "$ep_a")"

printf '\n%d ok / %d fail\n' "$pass" "$fail"
(( fail == 0 ))
