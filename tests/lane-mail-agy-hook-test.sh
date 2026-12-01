#!/usr/bin/env bash
# lane-mail-agy-hook-test.sh -- Exercise lane-mail-hook.sh's agy-prompt and
# agy-stop modes: the Antigravity CLI's camelCase hook input, the exact
# injectSteps / decision=continue output, the gates on invocationNum,
# continuationActive and terminationReason, and the rule that an agy mode
# prints exactly one JSON object on stdout and exits 0 on every path.
#
# No real lane-mail root and no real registry: the scripts run from a
# scratch copy whose fixed LANE_MAIL_ROOT line (lane-mail-lib.sh) points at
# a temp dir and whose LANES_DIR lines name a registry directory unique to
# this run under /tmp/claude-<uid>, removed on exit (the same arrangement
# as lane-mail-liveness-test.sh).
#
# Usage: tests/lane-mail-agy-hook-test.sh

set -uo pipefail

repo_dir="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"

pass=0
fail=0
ok() { printf '  ok    %s\n' "$1"; pass=$(( pass + 1 )); }
no() { printf '  FAIL  %s\n' "$1"; [[ -n "${2:-}" ]] && printf '        %s\n' "$2"; fail=$(( fail + 1 )); }
check() {
    if [[ "$2" == "$3" ]]; then ok "$1"; else no "$1" "expected '$2', got '$3'"; fi
}

scratch="$(mktemp -d)"
reg_name="lane-mail-agy-hook-test-$$"
reg_dir="/tmp/claude-$(id -u)/$reg_name"
cleanup() { rm -rf -- "$scratch" "$reg_dir" "$reg_dir-outside"; }
trap cleanup EXIT
unset CLAUDE_PID TMUX_PANE CLAUDE_CODE_SESSION_ID ANTIGRAVITY_CONVERSATION_ID

mkdir -p "$scratch/root" "$scratch/home" "$scratch/mods/lane-complete" "$reg_dir"
cp -r "$repo_dir/scripts" "$scratch/scripts"
cp -r "$repo_dir/mods/lane-complete/bin" "$scratch/mods/lane-complete/bin"
sed -i "s|^LANE_MAIL_ROOT=.*|LANE_MAIL_ROOT=$scratch/root|" "$scratch/scripts/lane-mail-lib.sh"
sed -i "s|^LANES_DIR=.*|LANES_DIR=\"/tmp/claude-\$(id -u)/$reg_name\"|" \
    "$scratch/scripts/lane-mail.sh" "$scratch/scripts/lane-mail-hook.sh"
export HOME="$scratch/home" PATH="$scratch/scripts:$PATH"
sc="$scratch/scripts/lane-mail.sh"
hook="$scratch/scripts/lane-mail-hook.sh"

conv="0b6f2a9e-1c3d-4e5f-8a7b-9c0d1e2f3a4b"   # invented
# agy hook input: the common fields plus whatever the event adds ($1).
agy_json() {
    jq -cn --arg c "$conv" --argjson extra "${1:-{\}}" \
        '{conversationId: $c, hookEventName: "X", cwd: "/tmp",
          transcriptPath: "/tmp/.system_generated/logs/transcript_full.jsonl",
          modelName: "gemini-4-neon"} + $extra'
}
# run <mode> <stdin>: sets out and rc.
run() { out="$(printf '%s' "$2" | "$hook" "$1" 2>/dev/null)"; rc=$?; }
# is_one_json: out is exactly one line holding one JSON value, and rc is 0.
is_one_json() {
    (( rc == 0 )) && [[ "$out" != *$'\n'* ]] && jq -e . >/dev/null 2>&1 <<<"$out"
}
silent() {  # silent <name>: out is exactly {} and rc 0
    if is_one_json && [[ "$(jq -c . <<<"$out")" == '{}' ]]; then ok "$1"; else no "$1" "rc=$rc out=$out"; fi
}

prompt_in() { agy_json "{\"hookEventName\":\"PreInvocation\",\"invocationNum\":$1}"; }
stop_in() {
    agy_json "{\"hookEventName\":\"Stop\",\"terminationReason\":\"$1\",\"continuationActive\":$2}"
}

printf '== no registration ==\n'

run agy-prompt "$(prompt_in 0)"
silent "agy-prompt with no registration prints {}"
run agy-stop "$(stop_in NO_TOOL_CALL false)"
silent "agy-stop with no registration prints {}"

printf '== registered, no mail ==\n'

env ANTIGRAVITY_CONVERSATION_ID="$conv" "$sc" register agylane >/dev/null 2>&1 \
    || no "register the agy session"
run agy-prompt "$(prompt_in 0)"
silent "agy-prompt with no unread mail prints {}"
run agy-stop "$(stop_in NO_TOOL_CALL false)"
silent "agy-stop with no unread mail prints {}"

printf '== registered, unread mail ==\n'

printf 'hi\n' | "$sc" send --to @agylane --subject "hello agy" --body - >/dev/null 2>&1 \
    || no "a message to @agylane is sent"
claude_banner="$(printf '{"session_id":"%s"}' "$conv" | "$hook" prompt)"
claude_stop="$(printf '{"session_id":"%s"}' "$conv" | "$hook" stop)"

run agy-prompt "$(prompt_in 0)"
if is_one_json && jq -e '
    keys == ["injectSteps"] and (.injectSteps | length) == 1
    and (.injectSteps[0] | keys) == ["systemMessage"]
    and (.injectSteps[0].systemMessage | keys) == ["systemMessage"]
    and (.injectSteps[0].systemMessage.systemMessage | type) == "string"' >/dev/null <<<"$out"; then
    ok "agy-prompt on invocationNum 0 injects one nested systemMessage step"
else
    no "agy-prompt on invocationNum 0 injects one nested systemMessage step" "rc=$rc out=$out"
fi
banner="$(jq -r '.injectSteps[0].systemMessage.systemMessage' <<<"$out")"
check "the injected banner is the prompt-mode banner" "$claude_banner" "$banner"
if [[ "$banner" == *"[lane-mail] @agylane: 1 unread"*"hello agy"* ]]; then
    ok "the banner names the lane and the message"
else
    no "the banner names the lane and the message" "$banner"
fi

run agy-prompt "$(prompt_in 1)"
silent "agy-prompt on invocationNum 1 prints {}"
run agy-prompt "$(prompt_in 7)"
silent "agy-prompt on invocationNum 7 prints {}"
run agy-prompt "$(agy_json '{"hookEventName":"PreInvocation"}')"
silent "agy-prompt with no invocationNum prints {}"

run agy-stop "$(stop_in NO_TOOL_CALL false)"
if is_one_json && jq -e 'keys == ["decision", "reason"] and .decision == "continue"' >/dev/null <<<"$out"; then
    ok "agy-stop on NO_TOOL_CALL blocks with decision=continue"
else
    no "agy-stop on NO_TOOL_CALL blocks with decision=continue" "rc=$rc out=$out"
fi
check "the reason is the stop-mode reason" "$(jq -r .reason <<<"$claude_stop")" "$(jq -r .reason <<<"$out")"

run agy-stop "$(stop_in NO_TOOL_CALL true)"
silent "agy-stop never blocks with continuationActive true"
for reason in ERROR USER_CANCELED MAX_STEPS MAX_TOKENS; do
    run agy-stop "$(stop_in "$reason" false)"
    silent "agy-stop on $reason prints {}"
done
run agy-stop "$(agy_json '{"hookEventName":"Stop","continuationActive":false}')"
silent "agy-stop with no terminationReason prints {}"

printf '== bad input ==\n'

run agy-prompt "$(jq -cn '{conversationId: "../x", invocationNum: 0}')"
silent "agy-prompt with a path for conversationId prints {}"
# A file named like the escape target must not be touched or read.
printf 'agylane\n' > "$reg_dir-outside"
run agy-prompt "$(jq -cn --arg c "../$reg_name-outside" '{conversationId: $c, invocationNum: 0}')"
silent "agy-prompt with ../<registry>-outside prints {}"
run agy-prompt '{"session_id":"'"$conv"'","invocationNum":0}'
silent "agy-prompt ignores a Claude-style session_id"
run agy-prompt 'not json'
silent "agy-prompt on unparsable input prints {} and exits 0"
run agy-stop ''
silent "agy-stop on empty input prints {} and exits 0"

printf '== last seen ==\n'

f="$reg_dir/$conv"
touch -d '3 days ago' "$f"
run agy-prompt "$(prompt_in 3)"
age=$(( $(date +%s) - $(stat -c %Y "$f") ))
if (( age < 60 )); then ok "every agy-prompt run marks the session seen"; else no "every agy-prompt run marks the session seen" "age ${age}s"; fi
touch -d '3 days ago' "$f"
run agy-stop "$(stop_in ERROR false)"
age=$(( $(date +%s) - $(stat -c %Y "$f") ))
if (( age < 60 )); then ok "agy-stop marks the session seen"; else no "agy-stop marks the session seen" "age ${age}s"; fi

printf '== mode check ==\n'

out="$("$hook" agy-bogus </dev/null 2>&1)"; rc=$?
if (( rc == 2 )) && [[ "$out" == *agy-prompt* ]]; then
    ok "an unknown mode is refused and the agy modes are named"
else
    no "an unknown mode is refused and the agy modes are named" "rc=$rc out=$out"
fi

printf '\n%d passed, %d failed\n' "$pass" "$fail"
(( fail == 0 ))
