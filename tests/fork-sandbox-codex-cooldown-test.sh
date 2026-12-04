#!/usr/bin/env bash
# fork-sandbox-codex-cooldown-test.sh -- the codex home cooldown
# (docs/credential-balancing.md, "Codex"): the usage-limit matcher, the
# expiry rules (message, rate-limit snapshot, 60-minute fallback, 7-day
# cap), the state file, the launch warning, and a local run recording one
# as soon as its codex leg dies. The k8s half (summary.json + collect) is in
# fork-sandbox-k8s-test.sh, beside the Claude cooldown's.
#
# Usage: tests/fork-sandbox-codex-cooldown-test.sh

set -uo pipefail

export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null

repo_dir="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
launcher="$repo_dir/scripts/fork-sandbox.sh"
# shellcheck source=../scripts/fork-sandbox-lib.sh
# shellcheck disable=SC1091  # plain shellcheck cannot follow it; use -x
source "$repo_dir/scripts/fork-sandbox-lib.sh"

export FORK_SANDBOX_RUN_SOURCE=test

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
    if [[ "$expected" == "$actual" ]]; then ok "$label"; else no "$label" "expected '$expected', got '$actual'"; fi
}
contains() {
    local label="$1" needle="$2" hay="$3"
    case "$hay" in
        *"$needle"*) ok "$label" ;;
        *) no "$label" "expected to find '$needle' in: $hay" ;;
    esac
}
newdir() {
    local d
    d="$(mktemp -d)"
    tmpdirs+=("$d")
    printf '%s' "$d"
}

fs_by_session_scratch="$(newdir)"
export FORK_SANDBOX_BY_SESSION_DIR="$fs_by_session_scratch"
launcher_home="$(newdir)"
mkdir -p "$launcher_home/src"
# Every cooldown below lands under a scratch XDG_STATE_HOME.
export XDG_STATE_HOME="$launcher_home/.local/state"
codex_file="$XDG_STATE_HOME/fork-sandbox/codex-cooldowns.json"
claude_file="$XDG_STATE_HOME/fork-sandbox/claude-cooldowns.json"

printf '== the matcher: which codex errors are usage limits ==\n'
for msg in \
    "You've hit your usage limit. Try again at 3:30 PM." \
    "You've hit your usage limit. Upgrade to Pro (https://openai.com/chatgpt/pricing), visit https://chatgpt.com/codex/settings/usage to purchase more credits or try again at Dec 7th, 2026 3:30 PM." \
    "USAGE LIMIT reached for this workspace" \
    "Rate limit reached for gpt-5 in organization org-x" \
    "exceeded retry limit, last status: 429 Too Many Requests" \
    "Quota exceeded. Check your plan and billing details." \
    "You are out of credits" \
    'insufficient_quota'; do
    if fs_codex_usage_limit_error "$msg"; then ok "a usage limit: $msg"; else no "a usage limit: $msg"; fi
done
for msg in "" "stream disconnected before completion" \
    "unexpected status 401 Unauthorized" "the turn failed" \
    "unexpected status 500 Internal Server Error" "context window exceeded"; do
    if fs_codex_usage_limit_error "$msg"; then no "not a usage limit: '$msg'"; else ok "not a usage limit: '$msg'"; fi
done
if fs_leg_error_retryable codex "You've hit your usage limit. Try again later."; then
    no "a codex usage-limit error is never retryable"
else
    ok "a codex usage-limit error is never retryable"
fi
if fs_claude_usage_limit_error "Rate limit reached for gpt-5"; then
    no "the Claude matcher is unchanged: a bare rate limit is not a Claude usage limit"
else
    ok "the Claude matcher is unchanged: a bare rate limit is not a Claude usage limit"
fi

printf '\n== the reset: message, snapshot, nothing ==\n'
# 2026-12-03T10:00:00Z.
now=1796292000
reset_of() { FS_COOLDOWN_TZ=UTC fs_codex_usage_limit_reset "$@"; }
check "a same-day 'Try again at' time parses (UTC zone)" "$(( now + 5*3600 + 1800 ))" \
    "$(reset_of "$now" "You've hit your usage limit. Try again at 3:30 PM." 0)"
check "a 'Try again at' time already past today is tomorrow's" "$(( now + 23*3600 ))" \
    "$(reset_of "$now" "You've hit your usage limit. Try again at 9:00 AM." 0)"
check "a dated 'Try again at' parses" "1796657400" \
    "$(reset_of "$now" "You've hit your usage limit. Try again at Dec 7th, 2026 3:30 PM." 0)"
check "a zoneless time is read in the process's zone when FS_COOLDOWN_TZ is unset" \
    "$(( now + 5*3600 + 1800 + 8*3600 ))" \
    "$(TZ=America/Los_Angeles fs_codex_usage_limit_reset "$now" "Try again at 3:30 PM." 0)"
check "a relative 'Try again in' parses" "$(( now + 2*86400 + 3*3600 + 5*60 ))" \
    "$(reset_of "$now" "You've hit your usage limit. Try again in 2 days 3 hours 5 minutes." 0)"
snap_dir="$(newdir)"
{
    printf '%s\n' '{"type":"thread.started"}'
    printf '%s\n' '{"timestamp":"2026-12-03T09:00:00.000Z","payload":{"type":"token_count","rate_limits":{"primary":{"used_percent":100.0,"resets_at":1796299200},"secondary":{"used_percent":40.0,"resets_at":1796900000}}}}'
    printf '%s\n' 'not json'
    printf '%s\n' '{"timestamp":"2026-12-03T09:59:00.000Z","payload":{"type":"token_count","rate_limits":{"primary":{"used_percent":100.0,"resets_in_seconds":7200},"secondary":{"used_percent":12.0,"resets_in_seconds":99999}}}}'
    printf '%s\n' '{"timestamp":"2026-12-03T09:59:30.000Z","payload":{"type":"token_count","rate_limits":{"primary":{"used_percent":55.0,"resets_at":1796990000}}}}'
} > "$snap_dir/rollout-a.jsonl"
check "no reset in the message: the newest full snapshot's reset (resets_in_seconds from its timestamp)" \
    "$(( 1796291940 + 7200 ))" \
    "$(reset_of "$now" "You've hit your usage limit. Try again later." 0 "$snap_dir")"
printf '%s\n' '{"type":"turn.failed","rate_limits":{"primary":{"used_percent":101,"resets_at":1796310000}}}' \
    > "$snap_dir/events.jsonl"
check "a snapshot in the leg's own --json stream counts, and the newest wins" "1796310000" \
    "$(reset_of "$now" "You've hit your usage limit." 0 "$snap_dir/rollout-a.jsonl" "$snap_dir/events.jsonl")"
touch -d '@1796000000' "$snap_dir/rollout-a.jsonl"
check "a rollout older than the leg is another leg's, and is skipped" "" \
    "$(reset_of "$now" "You've hit your usage limit." 1796200000 "$snap_dir/rollout-a.jsonl")"
check "the message wins over a snapshot" "$(( now + 5*3600 + 1800 ))" \
    "$(reset_of "$now" "Try again at 3:30 PM." 0 "$snap_dir/events.jsonl")"
check "no reset anywhere: nothing (the record falls back)" "" \
    "$(reset_of "$now" "Quota exceeded." 0)"

printf '\n== recording ==\n'
check "the state file is codex-cooldowns.json beside claude-cooldowns.json" \
    "$XDG_STATE_HOME/fork-sandbox/codex-cooldowns.json" "$(fs_codex_cooldown_file)"
home_a="$(newdir)"; home_b="$(newdir)"
t0="$(date +%s)"
out="$(fs_codex_cooldown_record "$home_a" "Quota exceeded.")"; rc=$?
until_a="$(jq -r --arg k "$home_a" '.[$k].until' "$codex_file" 2>/dev/null)"
if (( rc == 0 )) && [[ "$until_a" =~ ^[0-9]+$ ]] \
    && (( until_a >= t0 + 3590 && until_a <= t0 + 3605 )); then
    ok "no reset: a 60-minute cooldown"
else
    no "no reset: a 60-minute cooldown" "rc=$rc out='$out' until='$until_a'"
fi
fs_codex_cooldown_record "$home_b" "You've hit your usage limit." "$t0" "$(( t0 + 5000 ))" >/dev/null
check "a derived reset is the expiry" "$(( t0 + 5000 ))" \
    "$(jq -r --arg k "$home_b" '.[$k].until' "$codex_file")"
check "a second home keeps the first one's live cooldown" "true" \
    "$(jq -r --arg k "$home_a" 'has($k)' "$codex_file")"
fs_codex_cooldown_record "$home_b" "Try again in 30 days." "$t0" >/dev/null
check "any expiry is capped at 7 days from the failure" "$(( t0 + 7*86400 ))" \
    "$(jq -r --arg k "$home_b" '.[$k].until' "$codex_file")"
fs_codex_cooldown_record "$home_b" "x usage limit" "$t0" "$(( t0 + 30*86400 ))" >/dev/null
check "a derived reset is capped at 7 days too" "$(( t0 + 7*86400 ))" \
    "$(jq -r --arg k "$home_b" '.[$k].until' "$codex_file")"
if fs_codex_cooldown_record "$home_b" "Quota exceeded." "$(( t0 - 7200 ))" >/dev/null 2>&1; then
    no "a reset that passed before the record records nothing"
else
    ok "a reset that passed before the record records nothing"
fi
fs_codex_cooldown_record "$home_a/sub/.." "Quota exceeded." >/dev/null
check "the key is the canonical codex home" "2" "$(jq 'length' "$codex_file")"
(
    unset CODEX_HOME
    HOME="$launcher_home" fs_codex_cooldown_record default "Quota exceeded." >/dev/null
)
check "'default' is ~/.codex" "true" \
    "$(jq -r --arg k "$launcher_home/.codex" 'has($k)' "$codex_file")"
if [[ ! -e "$claude_file" ]]; then
    ok "a codex cooldown never touches claude-cooldowns.json"
else
    no "a codex cooldown never touches claude-cooldowns.json" "$(cat "$claude_file")"
fi
printf 'not json' > "$codex_file"
err="$(fs_codex_cooldown_warn "$home_a" 2>&1)"
contains "a corrupt state file is no cooldowns, with a warning naming codex" \
    "treating it as no codex home cooldowns" "$err"
fs_codex_cooldown_record "$home_a" "Quota exceeded." >/dev/null 2>&1
check "the next write replaces a corrupt file" "1" "$(jq 'length' "$codex_file")"

printf '\n== the launch warning ==\n'
warn="$(fs_codex_cooldown_warn "$home_a" 2>&1)"
contains "a cooling-down home gets one warning line naming it" \
    "Warning: codex home $home_a is cooling down until " "$warn"
check "...exactly one line" "1" "$(printf '%s\n' "$warn" | wc -l | tr -d ' ')"
check "a home with no cooldown prints nothing" "" "$(fs_codex_cooldown_warn "$home_b" 2>&1)"
rm -f -- "$codex_file"

printf '\n== a local run records the cooldown as soon as its codex leg dies ==\n'
new_project() {
    local d
    d="$(mktemp -d "$launcher_home/src/fs-codex-cooldown-test.XXXXXX")"
    (
        cd "$d" && git init -q . && git config user.email t@fork-sandbox.invalid \
            && git config user.name Tester && printf 'hello\n' > file.txt \
            && git add file.txt && git commit -q -m init
    ) >/dev/null 2>&1
    printf '%s' "$d"
}
proj="$(new_project)"; tmpdirs+=("$proj")
handoff_dir="$(mktemp -d /var/tmp/claude-scratch/fs-codex-cooldown-handoff.XXXXXX)"
tmpdirs+=("$handoff_dir")
handoff="$handoff_dir/handoff.md"
printf 'do the task\n' > "$handoff"
real_cfg="$(newdir)"
codex_home="$(newdir)"
printf '{"tokens":{"access_token":"e30.eyJleHAiOjQxMDI0NDQ4MDB9.sig","refresh_token":"fixture"}}\n' \
    > "$codex_home/auth.json"

# A claude-sandboxed stub standing in for a codex leg: it writes a rollout
# with a full primary window into the sessions dir it is bound, then dies
# with a turn.failed usage-limit message ($STUB_MSG) and exit 1.
# $STUB_SESSIONS names a --session-state dir, which the runner binds in
# place of codex-sessions, for the stub to write its rollout into instead.
stub="$(mktemp -d /var/tmp/claude-scratch/fs-codex-cooldown-stub.XXXXXX)"
tmpdirs+=("$stub")
cat > "$stub/claude-sandboxed" <<'STUB'
#!/usr/bin/env bash
cat >/dev/null
prev="" sess=""
for a in "$@"; do
    [[ "$prev" == --bind-rw-at && ( "$a" == */codex-sessions \
        || ( -n "${STUB_SESSIONS:-}" && "$a" == "$STUB_SESSIONS" ) ) ]] && sess="$a"
    prev="$a"
done
if [[ -n "$sess" && -n "${STUB_RESET:-}" ]]; then
    mkdir -p "$sess/2026/12/03"
    jq -cn --argjson r "$STUB_RESET" \
        '{timestamp: "2026-12-03T09:00:00Z", payload: {type: "token_count",
          rate_limits: {primary: {used_percent: 100, resets_at: $r}}}}' \
        > "$sess/2026/12/03/rollout-x.jsonl"
fi
# $STUB_RESUME_FAIL: an attempt carrying the resume splice dies the way
# codex does on a missing rollout (stderr only, exit 1), so the runner's
# fresh rerun is the attempt that reaches $STUB_MSG.
if [[ -n "${STUB_RESUME_FAIL:-}" ]]; then
    for a in "$@"; do
        if [[ "$a" == resume ]]; then
            echo "Error: thread/resume: thread/resume failed: no rollout found for thread id 00000000-0000-0000-0000-000000000000 (code -32600)" >&2
            exit 1
        fi
    done
fi
printf '%s\n' '{"type":"thread.started","thread_id":"t"}'
if [[ -n "${STUB_MSG:-}" ]]; then
    jq -cn --arg m "$STUB_MSG" '{type: "turn.failed", error: {message: $m}}'
    exit 1
fi
printf '%s\n' '{"type":"turn.completed","usage":{"input_tokens":1,"output_tokens":1}}'
exit 0
STUB
cat > "$stub/sandbox-backend-fake-image" <<'STUB'
#!/usr/bin/env bash
if [[ "${1:-}" == "--capabilities" ]]; then
    printf 'toolchain=image\n'
    exit 0
fi
exit 0
STUB
chmod +x "$stub"/*

# shellcheck disable=SC2120  # optional extra launcher flags
launch() {
    HOME="$launcher_home" PATH="$stub:$PATH" FORK_SANDBOX_CONFIG_DIR="$real_cfg" \
        CODEX_HOME="$codex_home" FORK_SANDBOX_BACKEND=fake-image \
        timeout 60 "$launcher" --foreground --harness codex "$@" "$proj" "$handoff" 2>&1
}
run_dir_of() { printf '%s\n' "$1" | sed -n 's/^  run dir:  *//p' | head -1; }

snap_reset=$(( $(date +%s) + 9000 ))
# shellcheck disable=SC2119
out="$(STUB_RESET="$snap_reset" STUB_MSG="You've hit your usage limit. Try again later." launch)"
rd="$(run_dir_of "$out")"; [[ -n "$rd" ]] && tmpdirs+=("$rd")
check "the codex home gets a cooldown until the rollout snapshot's reset" "$snap_reset" \
    "$(jq -r --arg k "$codex_home" '.[$k].until // empty' "$codex_file" 2>/dev/null)"
want_iso="$(date -u -d "@$snap_reset" +%Y-%m-%dT%H:%M:%SZ)"
contains "the run says which codex home is cooled down, and until when" \
    "codex home $codex_home is cooled down until $want_iso" "$out"
if [[ -n "$rd" && -s "$rd/summary.json" ]]; then
    check "summary.json carries codex_cooldown_until" "$want_iso" \
        "$(jq -r '.codex_cooldown_until // empty' "$rd/summary.json")"
    check "summary.json carries the message, the failure time and the reset" \
        "You've hit your usage limit. Try again later.|true|$snap_reset" \
        "$(jq -r '"\(.codex_usage_limit_error)|\(.codex_usage_limit_at | type == "number")|\(.codex_usage_limit_reset)"' "$rd/summary.json")"
    check "the leg was not retried" "0" "$(jq -r '.leg_retries // 0' "$rd/summary.json")"
    if [[ ! -e "$claude_file" ]]; then
        ok "a codex failure records no Claude cooldown"
    else
        no "a codex failure records no Claude cooldown" "$(cat "$claude_file")"
    fi
else
    no "the usage-limit run left a summary.json" "$out"
fi

printf '\n== the next launch on that home warns and goes ahead ==\n'
# shellcheck disable=SC2119
out2="$(launch)"; rc2=$?
rd2="$(run_dir_of "$out2")"; [[ -n "$rd2" ]] && tmpdirs+=("$rd2")
if (( rc2 == 0 )) && [[ -n "$rd2" ]]; then
    ok "a cooling-down codex home is never refused"
else
    no "a cooling-down codex home is never refused" "rc=$rc2: $out2"
fi
contains "...but warned about, with its expiry" \
    "Warning: codex home $codex_home is cooling down until $want_iso" "$out2"
check "...in one line" "1" "$(printf '%s\n' "$out2" | grep -c 'Warning: codex home')"
if [[ -n "$rd2" ]] && ! jq -e 'has("codex_cooldown_until") or has("codex_usage_limit_error")' \
    "$rd2/summary.json" >/dev/null 2>&1; then
    ok "a run that recorded nothing has no codex cooldown keys"
else
    no "a run that recorded nothing has no codex cooldown keys" "$(cat "$rd2/summary.json" 2>/dev/null)"
fi

printf '\n== an ordinary codex failure behaves as before ==\n'
rm -f -- "$codex_file"
# shellcheck disable=SC2119
out3="$(STUB_MSG="stream disconnected before completion" launch)"
rd3="$(run_dir_of "$out3")"; [[ -n "$rd3" ]] && tmpdirs+=("$rd3")
if [[ ! -e "$codex_file" ]]; then
    ok "a non-usage-limit failure records no cooldown"
else
    no "a non-usage-limit failure records no cooldown" "$(cat "$codex_file")"
fi
if [[ -n "$rd3" ]]; then
    check "...its harness_error is as before" "stream disconnected before completion" \
        "$(jq -r '.harness_error // empty' "$rd3/summary.json")"
    check "...and it carries no codex cooldown keys" "false" \
        "$(jq -r 'has("codex_usage_limit_error") or has("codex_cooldown_until")' "$rd3/summary.json")"
fi

printf '\n== a fresh rerun after a failed codex resume is checked too ==\n'
rm -f -- "$codex_file"
resume_state="$(mktemp -d /var/tmp/claude-scratch/fs-codex-cooldown-state.XXXXXX)"; tmpdirs+=("$resume_state")
# shellcheck disable=SC2119
out4="$(STUB_RESUME_FAIL=1 STUB_SESSIONS="$resume_state" STUB_RESET="$snap_reset" \
    STUB_MSG="You've hit your usage limit. Try again later." \
    launch --session-state "$resume_state" \
    --resume-session 0123abcd-4567-89ab-cdef-0123456789ab)"
rd4="$(run_dir_of "$out4")"; [[ -n "$rd4" ]] && tmpdirs+=("$rd4")
contains "the resume failed and was rerun fresh" "codex resume failed, retrying fresh" "$out4"
check "the rerun's usage limit puts the codex home on a cooldown" "$snap_reset" \
    "$(jq -r --arg k "$codex_home" '.[$k].until // empty' "$codex_file" 2>/dev/null)"
if [[ -n "$rd4" && -s "$rd4/summary.json" ]]; then
    check "...and summary.json carries it" "$want_iso|You've hit your usage limit. Try again later." \
        "$(jq -r '"\(.codex_cooldown_until)|\(.codex_usage_limit_error)"' "$rd4/summary.json")"
else
    no "the resumed usage-limit run left a summary.json" "$out4"
fi
check "...recorded once" "1" "$(printf '%s\n' "$out4" | grep -c 'is cooled down until')"

printf '\n%s passed, %s failed\n' "$pass" "$fail"
(( fail == 0 ))
