#!/usr/bin/env bash
# shellcheck extended-analysis=false  # see shellcheck-memory-budget-test.sh
# tests/postmaster/24-composed-seats.sh — fork-sandbox-postmaster.sh: seats
# with a fleet `pipelines:` table. The wake-when gate's size token picks the
# row (every fallback picks `default`), the choice survives retry, a held
# release and a superseded fetch-wait, a composed wake's argv is exactly
# decision 4's on both backends, a composed `sets` seat always starts from
# the review target, the gate may pick the start sha, a finalize script's
# exit 2 gets one cover-only retry and a hold keeps new mail pending until
# it clears, an operator's wake runs a finalize seat's gate advisory for
# its floor and checkout alone, a dead review leg keeps a composed wake from posting (a
# preset seat's harvest is unchanged), and seats without the key are
# untouched -- including
# the fetch-wait record a re-freeze queues for one beneath a composed wake.
#
# Usage: tests/postmaster/24-composed-seats.sh  (or all files at once:
# tests/fork-sandbox-postmaster-test.sh)

set -uo pipefail

# shellcheck source-path=SCRIPTDIR source=lib.sh
source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/lib.sh"

# ============================================================
printf '\n== composed seats: fixtures ==\n'
# ============================================================

export FORK_SANDBOX_POSTMASTER_K8S_DETACH=inline
new_root K8S_TEST_CONFIG_DIR
export FORK_SANDBOX_CONFIG_DIR="$K8S_TEST_CONFIG_DIR"
k8s_wake_fixture
export FORK_SANDBOX_POSTMASTER_K8S="$K8S_WAKE_BIN/fork-sandbox-k8s.sh"

for cs_seat in pam pag; do
    printf 'Composed fixture seat.\n' > "$FORK_SANDBOX_PERSONAS_DIR/$cs_seat.md"
done
# pex (local) and pek (k8s) set fleet.yaml `thinking`: the --effort of every
# code and plan segment. Their persona's own thinking stays ignored.
for cs_seat in pex pek; do
    printf -- '---\nthinking: low\n---\nComposed fixture seat.\n' \
        > "$FORK_SANDBOX_PERSONAS_DIR/$cs_seat.md"
done
# pat (local) and pak (k8s) wear a shared persona's defaults: a composed
# seat ignores them, so check passes and no wake carries them (the "no
# --harness/--model/--effort/--preset" checks below).
for cs_seat in pat pak; do
    printf -- '---\nharness: claude\nmodel: opus\nthinking: high\npreset: x\n---\nComposed fixture seat.\n' \
        > "$FORK_SANDBOX_PERSONAS_DIR/$cs_seat.md"
done
# Not .md: a .md here would also be a bare-persona agent.
printf 'Read the bridge twice.\n' > "$FORK_SANDBOX_PERSONAS_DIR/pat-brief.txt"
printf 'exit 0\n' > "$FORK_SANDBOX_PERSONAS_DIR/pat-finalize.sh"
# One `sets` seat per fleet: pat takes it from ken in this file.
sed -i '/^  ken:$/,/^  kai:$/{/review-target: sets/d}' "$FORK_SANDBOX_FLEET_FILE"
sed -i 's/^agents:$/agents:\
  pat:\
    pipelines: {default: copus1-ropus1, xs: csonnet1-ropus1, l: pfable1-copus1-ropus3, cx: csol1-ropus1}\
    wake-when: gate\
    review-target: sets\
    refresh-at: 0.5\
    review-brief: pat-brief.txt\
    finalize: pat-finalize.sh\
  pam:\
    pipelines: {default: copus1-ropus1, plan: pfable1-copus1-ropus1}\
  pak:\
    backend: k8s\
    pipelines: {default: copus1-ropus1, xs: csonnet1-ropus1}\
    wake-when: gate\
    finalize: pat-finalize.sh\
  pag:\
    backend: k8s\
    grant: required\
    pipelines: {default: copus1-ropus1, l: pfable1-copus1-ropus3}\
    wake-when: gate\
  pex:\
    thinking: xhigh\
    pipelines: {default: copus1-rastra1, l: copus1-rastra1-ropus1-mopus1}\
    wake-when: gate\
  pek:\
    backend: k8s\
    thinking: xhigh\
    pipelines: {default: copus1-ropus1, l: copus1-ropus1-ropus1-mopus1}\
    wake-when: gate/' "$FORK_SANDBOX_FLEET_FILE"
sed -i 's/^  karen:$/  karen:\n    wake-when: gate/; s/^  alice: {}$/  alice:\n    wake-when: gate/' \
    "$FORK_SANDBOX_FLEET_FILE"
if "$FLEET" check >/dev/null 2>&1; then
    ok "composed fixture fleet passes fleet check"
else
    no "composed fixture fleet passes fleet check" "$("$FLEET" check 2>&1)"
fi

new_root CS_HOOKS
new_root CS_OUT
# shellcheck disable=SC2031  # the subshell is lib.sh's hk_call, not this scope
export CS_OUT FORK_SANDBOX_HOOKS_DIR="$CS_HOOKS"
# The gate wakes everyone; it writes $CS_OUT/size (and floor) into the
# files the postmaster named, when those exist, and records its env.
cat > "$CS_HOOKS/wake-when.gate" <<'GATE'
#!/usr/bin/env bash
echo "$FS_HOOK_AGENT" >> "$CS_OUT/calls"
env | grep '^FS_HOOK_' | sort > "$CS_OUT/env-$FS_HOOK_AGENT"
if [[ -n "${FS_HOOK_PIPELINE_SIZE_FILE:-}" && -f "$CS_OUT/size" ]]; then
    cat "$CS_OUT/size" > "$FS_HOOK_PIPELINE_SIZE_FILE"
fi
if [[ -n "${FS_HOOK_FINALIZE_FLOOR_FILE:-}" && -f "$CS_OUT/floor" ]]; then
    cat "$CS_OUT/floor" > "$FS_HOOK_FINALIZE_FLOOR_FILE"
fi
if [[ -n "${FS_HOOK_CHECKOUT_FILE:-}" && -f "$CS_OUT/checkout" ]]; then
    cat "$CS_OUT/checkout" > "$FS_HOOK_CHECKOUT_FILE"
fi
# $CS_OUT/sleep and $CS_OUT/rc, when present: the advisory-run checks'
# timeout and verdicts (a gate that ignores FS_HOOK_ADVISORY).
[[ ! -f "$CS_OUT/sleep" ]] || sleep "$(cat "$CS_OUT/sleep")"
exit "$(cat "$CS_OUT/rc" 2>/dev/null || echo 0)"
GATE
chmod +x "$CS_HOOKS/wake-when.gate"

cs_calls() { [[ -f "$CS_OUT/calls" ]] && wc -l < "$CS_OUT/calls" || echo 0; }
# The newest stub call's argv, one arg per line.
last_call() { awk '/^----CALL----$/{buf=""; next} {buf = buf $0 "\n"} END{printf "%s", buf}' "$STUB_ARGV_LOG"; }
flag_count() { last_call | grep -cxF -- "$1"; }
flag_value() { last_call | awk -v f="$1" 'found{print; exit} $0==f{found=1}'; }
cs_new_store() {
    new_scratch_root FORK_SANDBOX_MAIL_ROOT
    export FORK_SANDBOX_MAIL_ROOT
    PM_STATE_DIR="$FORK_SANDBOX_MAIL_ROOT/.postmaster"
    : > "$STUB_ARGV_LOG"
    rm -f -- "$CS_OUT/calls" "$CS_OUT/size" "$CS_OUT/floor" "$CS_OUT/checkout" "$CS_OUT"/env-* \
        "$CS_OUT/rc" "$CS_OUT/sleep"
}
# cs_wake <agent> [size-token]: a fresh store, one message to <agent>, one pass.
cs_wake() {
    cs_new_store
    [[ $# -lt 2 ]] || printf '%s' "$2" > "$CS_OUT/size"
    cs_mid="$(send_msg '@carol' "@$1" 'composed topic' 'please fix' 8)"
    cs_tid="$(thread_of "$cs_mid")"
    once
}
pipeline_events() { grep -F 'pm pipeline ' "$work/once.out" || true; }
checkout_events() { grep -F 'pm checkout ' "$work/once.out" || true; }

# ============================================================
printf '\n== composed seats: the gate picks the row ==\n'
# ============================================================

cs_wake pat xs
check "size: the gate's xs token runs the xs row" "csonnet1-ropus1" "$(flag_value --pipeline)"
contains "size: the pipeline event names the choice, the raw token and the spec" \
    "$(pipeline_events)" "agent=pat size=xs requested=xs spec=csonnet1-ropus1 floor=-"
check "size: one pipeline event per wake" 1 "$(pipeline_events | wc -l)"

for cs_case in "none:" "empty:" "upper:XS" "spaced:x y" "unknown:nosuch" "two-lines:xs
l"; do
    cs_label="${cs_case%%:*}" cs_tok="${cs_case#*:}"
    if [[ "$cs_label" == none ]]; then cs_wake pat; else cs_wake pat "$cs_tok"; fi
    check "fallback ($cs_label): the default row runs" "copus1-ropus1" "$(flag_value --pipeline)"
    contains "fallback ($cs_label): the event says size=default" "$(pipeline_events)" \
        "agent=pat size=default requested="
done
cs_wake pat "XS"
contains "fallback: the raw token is shown as written" "$(pipeline_events)" "requested=XS spec="
cs_wake pat
contains "fallback: no token shows requested=-" "$(pipeline_events)" "requested=- spec=copus1-ropus1"

cs_wake pam
check "no gate: the default row runs" "copus1-ropus1" "$(flag_value --pipeline)"
contains "no gate: the event says requested=-" "$(pipeline_events)" \
    "agent=pam size=default requested=- spec=copus1-ropus1 floor=-"

cs_new_store
printf 'l' > "$CS_OUT/size"
printf 'do it\n' > "$work/body.tmp"
cs_mid="$("$MAIL" send --from '@operator' --to '@pat' --subject 'operator topic' \
    --body "$work/body.tmp" --hops 8 2>/dev/null)"
once
check "operator mail: a finalize seat's gate runs once, advisory" "1|FS_HOOK_ADVISORY=1" \
    "$(cs_calls)|$(grep -x 'FS_HOOK_ADVISORY=1' "$CS_OUT/env-pat")"
check "operator mail: the default row runs, whatever size the gate wrote" "copus1-ropus1" \
    "$(flag_value --pipeline)"
contains "operator mail: ... and the event says requested=-" "$(pipeline_events)" \
    "size=default requested=- spec=copus1-ropus1"
cs_new_store
printf 'l' > "$CS_OUT/size"
"$MAIL" send --from '@operator' --to '@pex' --subject 'operator topic' \
    --body "$work/body.tmp" --hops 8 >/dev/null 2>&1
once
check "operator mail: a seat without finalize runs no gate" 0 "$(cs_calls)"
check "operator mail: ... and the default row" "copus1-rastra1" "$(flag_value --pipeline)"
not_contains "operator mail: ... and logs no advisory-gate" "$(cat "$work/once.out")" "advisory-gate"

# ============================================================
printf '\n== composed seats: spawn args ==\n'
# ============================================================

cs_wake pat xs
for cs_flag in --pipeline --branch --network --clone-dir --wake-reply --review-brief \
    --finalize-script --thread-dir; do
    check "local args: $cs_flag is passed" 1 "$(flag_count "$cs_flag")"
done
check "local args: --review-brief names the seat's brief" \
    "$FORK_SANDBOX_PERSONAS_DIR/pat-brief.txt" "$(flag_value --review-brief)"
check "local args: --finalize-script names the seat's script" \
    "$FORK_SANDBOX_PERSONAS_DIR/pat-finalize.sh" "$(flag_value --finalize-script)"
for cs_flag in --harness --model --effort --pi-args --preset --timeout; do
    check "local args: no $cs_flag" 0 "$(flag_count "$cs_flag")"
done
cs_env="$(latest_env_for_agent pat)"
check "record: PIPELINE_SIZE" "xs" "$(env_val "$cs_env" PIPELINE_SIZE)"
check "record: PIPELINE_SPEC" "csonnet1-ropus1" "$(env_val "$cs_env" PIPELINE_SPEC)"
check "record: FINALIZE_FLOOR empty without a floor" "" "$(env_val "$cs_env" FINALIZE_FLOOR)"
check "record: HARNESS/MODEL are step 1's seat" "claude sonnet" \
    "$(env_val "$cs_env" HARNESS) $(env_val "$cs_env" MODEL)"

cs_wake pak xs
for cs_flag in --pipeline --k8s --outbox-dir --network --wake-reply --finalize-script; do
    check "k8s args: $cs_flag is passed" 1 "$(flag_count "$cs_flag")"
done
check "k8s args: the xs row" "csonnet1-ropus1" "$(flag_value --pipeline)"
for cs_flag in --timeout --harness --model --effort --pi-args --preset --review-brief; do
    check "k8s args: no $cs_flag" 0 "$(flag_count "$cs_flag")"
done

# fleet.yaml `thinking` on a composed seat rides as --effort, on every row
# and both backends; the launcher applies it to the code and plan segments.
for cs_case in pex: pex:l pek: pek:l; do
    cs_seat="${cs_case%%:*}" cs_size="${cs_case#*:}"
    if [[ -n "$cs_size" ]]; then cs_wake "$cs_seat" "$cs_size"; else cs_wake "$cs_seat"; fi
    check "thinking ($cs_seat ${cs_size:-default}): --effort is passed once" 1 "$(flag_count --effort)"
    check "thinking ($cs_seat ${cs_size:-default}): --effort is fleet.yaml's, not the persona's" \
        xhigh "$(flag_value --effort)"
    check "thinking ($cs_seat ${cs_size:-default}): still a composed wake" 1 "$(flag_count --wake-reply)"
done
check "thinking: the l row runs the four-segment spec" "copus1-ropus1-ropus1-mopus1" \
    "$(flag_value --pipeline)"
check "thinking: the k8s wake is a k8s wake" 1 "$(flag_count --k8s)"

# Session args follow step 1: kept for a claude code step, dropped for a
# plan-first or codex-first row; --refresh-at follows the same rule.
cs_wake pat
check "session: a claude-code-first row passes --session-state" 1 "$(flag_count --session-state)"
check "session: ... and --refresh-at" "0.5" "$(flag_value --refresh-at)"
finish_run pat 0 11111111-2222-3333-4444-555555555555
once
printf 'xs' > "$CS_OUT/size"
: > "$STUB_ARGV_LOG"
reply_msg '@carol' "$cs_mid" 'more please' >/dev/null
once
once
check "session: a later claude-code-first wake resumes the recorded session" \
    "11111111-2222-3333-4444-555555555555" "$(flag_value --resume-session)"
for cs_row in l cx; do
    cs_wake pat "$cs_row"
    for cs_flag in --session-state --resume-session --session-id --refresh-at; do
        check "session: the $cs_row row passes no $cs_flag" 0 "$(flag_count "$cs_flag")"
    done
done
cs_wake pam
check "session: pam's claude-code-first default keeps --session-state" 1 "$(flag_count --session-state)"

# ============================================================
printf '\n== composed seats: size survives admission ==\n'
# ============================================================

export FORK_SANDBOX_POSTMASTER_RETRY_BACKOFF=0,0
cs_wake pat xs
cs_calls_before="$(cs_calls)"
finish_run pat 1
once
: > "$STUB_ARGV_LOG"
: > "$work/once.out"
once
check "retry: the retry wake reuses the admitted xs row" "csonnet1-ropus1" "$(flag_value --pipeline)"
check "retry: the gate is not asked again" "$cs_calls_before" "$(cs_calls)"
contains "retry: the event says requested=-" "$(pipeline_events)" "size=xs requested=- spec=csonnet1-ropus1"

cs_wake pat xs
finish_run pat 1
sed -i '/^PIPELINE_SIZE=/d' "$(latest_env_for_agent pat)"
once
: > "$STUB_ARGV_LOG"
once
check "retry: a run record with no size retries on default" "copus1-ropus1" "$(flag_value --pipeline)"
unset FORK_SANDBOX_POSTMASTER_RETRY_BACKOFF

cs_wake pag l
check "held: no spawn before the grant" 0 "$(grep -c -- '----CALL----' "$STUB_ARGV_LOG")"
check "held: the held record carries the admitted size" "l" \
    "$(env_val "$PM_STATE_DIR/held/$cs_tid/pag" SIZE)"
cs_calls_before="$(cs_calls)"
"$MAIL" grant "$cs_tid" --allow-namespace ns-a --reach-probe svc.ns-a:80 >/dev/null 2>&1
: > "$STUB_ARGV_LOG"
once
check "held: the release runs the admitted l row" "pfable1-copus1-ropus3" "$(flag_value --pipeline)"
check "held: the release does not ask the gate" "$cs_calls_before" "$(cs_calls)"

cs_wake pag l
sed -i '/^SIZE=/d' "$PM_STATE_DIR/held/$cs_tid/pag"
"$MAIL" grant "$cs_tid" --allow-namespace ns-a --reach-probe svc.ns-a:80 >/dev/null 2>&1
: > "$STUB_ARGV_LOG"
once
check "held: a held record with no size releases on default" "copus1-ropus1" "$(flag_value --pipeline)"

# ============================================================
printf '\n== composed seats: the finalize floor ==\n'
# ============================================================

cs_floor="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
cs_new_store
printf 'xs' > "$CS_OUT/size"
printf '%s\n' "$cs_floor" > "$CS_OUT/floor"
cs_mid="$(send_msg '@carol' '@pat' 'floor topic' 'fold it' 8)"
cs_tid="$(thread_of "$cs_mid")"
once
check "floor: a valid floor is passed" "$cs_floor" "$(flag_value --finalize-floor)"
contains "floor: the event names it" "$(pipeline_events)" "spec=csonnet1-ropus1 floor=$cs_floor"
check "floor: the run record keeps it" "$cs_floor" \
    "$(env_val "$(latest_env_for_agent pat)" FINALIZE_FLOOR)"
export FORK_SANDBOX_POSTMASTER_RETRY_BACKOFF=0,0
finish_run pat 1
once
: > "$STUB_ARGV_LOG"
once
check "floor: a retry reuses the admitted floor" "$cs_floor" "$(flag_value --finalize-floor)"
unset FORK_SANDBOX_POSTMASTER_RETRY_BACKOFF
for cs_bad in abc "${cs_floor:0:39}"; do
    cs_new_store
    printf '%s' "$cs_bad" > "$CS_OUT/floor"
    send_msg '@carol' '@pat' 'bad floor' 'x' 8 >/dev/null
    once
    check "floor: malformed '$cs_bad' passes no --finalize-floor" 0 "$(flag_count --finalize-floor)"
    contains "floor: ... and the event says floor=-" "$(pipeline_events)" "floor=-"
done
cs_wake pat
check "floor: no floor file, no --finalize-floor" 0 "$(flag_count --finalize-floor)"
contains "gate env: a pipelines seat gets the size file" "$(cat "$CS_OUT/env-pat")" \
    "FS_HOOK_PIPELINE_SIZE_FILE="
contains "gate env: a finalize seat gets the floor file" "$(cat "$CS_OUT/env-pat")" \
    "FS_HOOK_FINALIZE_FLOOR_FILE="
cs_wake pak
cs_new_store
send_msg '@carol' '@pag' 'gate env' 'x' 8 >/dev/null
once
not_contains "gate env: a seat without finalize gets no floor file" "$(cat "$CS_OUT/env-pag")" \
    "FS_HOOK_FINALIZE_FLOOR_FILE"

# ============================================================
printf '\n== composed seats: the gate picks the start sha ==\n'
# ============================================================

# A commit in the project repo that is not HEAD (nor on any branch), the
# shape of a pushed integration head the seat has not seen yet.
cs_start="$(git -C "$PROJECT_DIR" -c user.email=test@example.com -c user.name=test \
    commit-tree -p "$(git -C "$PROJECT_DIR" rev-parse HEAD)" -m 'pushed head' \
    "$(git -C "$PROJECT_DIR" rev-parse 'HEAD^{tree}')")"
# cs_start_wake <agent> <checkout-token> [floor]: one gated wake.
cs_start_wake() {
    cs_new_store
    printf '%s' "$2" > "$CS_OUT/checkout"
    [[ $# -lt 3 ]] || printf '%s\n' "$3" > "$CS_OUT/floor"
    cs_mid="$(send_msg '@carol' "@$1" 'start topic' 'carry it' 8)"
    cs_tid="$(thread_of "$cs_mid")"
    once
}
cs_start_wake pat "$cs_start"
check "start (local): the gate's sha is the one --checkout" "1 $cs_start" \
    "$(flag_count --checkout) $(flag_value --checkout)"
check "start (local): the run record keeps it" "$cs_start" \
    "$(env_val "$(latest_env_for_agent pat)" CHECKOUT)"
contains "start (local): the pipeline event names it" "$(pipeline_events)" \
    "spec=copus1-ropus1 floor=- checkout=$cs_start"
not_contains "start (local): ... and refuses nothing" "$(pipeline_events)" "checkout_requested="
contains "gate env: a pipelines seat gets the checkout file" "$(cat "$CS_OUT/env-pat")" \
    "FS_HOOK_CHECKOUT_FILE=$PM_STATE_DIR/wake-gate."
cs_start_wake pak "$cs_start"
check "start (k8s): the gate's sha is the one --checkout" "1 $cs_start" \
    "$(flag_count --checkout) $(flag_value --checkout)"
check "start (k8s): the run record keeps it" "$cs_start" \
    "$(env_val "$(latest_env_for_agent pak)" CHECKOUT)"
cs_start_wake pam "$cs_start"
check "start (no gate): pam takes no --checkout" 0 "$(flag_count --checkout)"
contains "start (no gate): the event says checkout=-" "$(pipeline_events)" "floor=- checkout=-"

# Every fallback keeps today's checkout (pat, `sets` with no target and
# no lineage: none), and the event shows what was refused.
cs_absent="$(printf 'deadbeef%.0s' 1 2 3 4 5)"
for cs_case in "none:" "empty:" "short:abc" "39-hex:${cs_start:0:39}" "two-lines:$cs_start
$cs_start" "absent:$cs_absent" "upper:${cs_start^^}"; do
    cs_label="${cs_case%%:*}" cs_tok="${cs_case#*:}"
    if [[ "$cs_label" == none ]]; then
        cs_wake pat
    else
        cs_start_wake pat "$cs_tok"
    fi
    check "start fallback ($cs_label): no --checkout, as without a gate sha" 0 "$(flag_count --checkout)"
    contains "start fallback ($cs_label): the event says checkout=-" "$(pipeline_events)" "checkout=-"
    check "start fallback ($cs_label): the record's CHECKOUT is empty" "" \
        "$(env_val "$(latest_env_for_agent pat)" CHECKOUT)"
    case "$cs_label" in
        none|empty) not_contains "start fallback ($cs_label): nothing shown as refused" \
            "$(pipeline_events)" "checkout_requested=" ;;
        *) contains "start fallback ($cs_label): the raw token is shown as refused" \
            "$(pipeline_events)" "checkout=- checkout_requested=$(printf '%s' "$cs_tok" | tr -d ' \n' | head -c 64)" ;;
    esac
done
# A sets seat with a review target: a refused sha keeps the target.
k8s_rt1_seed
cs_new_store
printf 'abc' > "$CS_OUT/checkout"
printf 'revise\n' > "$work/body.tmp"
cs_mid="$("$MAIL" send --from '@carol' --to '@pat' --subject 'target start' \
    --body "$work/body.tmp" --hops 8 --review-target "$rt1_branch:$rt1_sha" 2>/dev/null)"
once
check "start fallback (target): a refused sha keeps the review target" "$rt1_sha" "$(flag_value --checkout)"
cs_new_store
printf '%s' "$cs_start" > "$CS_OUT/checkout"
cs_mid="$("$MAIL" send --from '@carol' --to '@pat' --subject 'target start' \
    --body "$work/body.tmp" --hops 8 --review-target "$rt1_branch:$rt1_sha" 2>/dev/null)"
cs_tid="$(thread_of "$cs_mid")"
once
check "start (target): a valid sha wins over the review target" "1 $cs_start" \
    "$(flag_count --checkout) $(flag_value --checkout)"
check "start (target): the review-target records are still written" "$rt1_sha $rt1_sha" \
    "$(env_val "$(latest_env_for_agent pat)" WOKEN_AT_SHA) $(env_val "$(latest_env_for_agent pat)" REVIEW_TARGET_SHA)"

# Admission: a retry, a held release and a fetch-wait re-dispatch reuse it.
export FORK_SANDBOX_POSTMASTER_RETRY_BACKOFF=0,0
cs_start_wake pat "$cs_start"
cs_calls_before="$(cs_calls)"
rm -f -- "$CS_OUT/checkout"
finish_run pat 1
once
: > "$STUB_ARGV_LOG"
: > "$work/once.out"
once
check "start retry: the retry reuses the admitted sha" "1 $cs_start" \
    "$(flag_count --checkout) $(flag_value --checkout)"
check "start retry: the gate is not asked again" "$cs_calls_before" "$(cs_calls)"
contains "start retry: the event names it" "$(pipeline_events)" "checkout=$cs_start"
unset FORK_SANDBOX_POSTMASTER_RETRY_BACKOFF
cs_start_wake pag "$cs_start"
check "start held: the held record carries the admitted sha" "$cs_start" \
    "$(env_val "$PM_STATE_DIR/held/$cs_tid/pag" CHECKOUT)"
rm -f -- "$CS_OUT/checkout"
cs_calls_before="$(cs_calls)"
"$MAIL" grant "$cs_tid" --allow-namespace ns-a --reach-probe svc.ns-a:80 >/dev/null 2>&1
: > "$STUB_ARGV_LOG"
once
check "start held: the release checks out the admitted sha" "1 $cs_start" \
    "$(flag_count --checkout) $(flag_value --checkout)"
check "start held: the release does not ask the gate" "$cs_calls_before" "$(cs_calls)"

# A gate floor reaches the runner unchanged beside the gate's sha; whether
# it is an ancestor is the runner's existing floor-not-ancestor check (the
# finalize suite proves that against the checkout).
cs_floor_side="$(git -C "$PROJECT_DIR" -c user.email=test@example.com -c user.name=test \
    commit-tree -p "$(git -C "$PROJECT_DIR" rev-parse HEAD)" -m 'side floor' \
    "$(git -C "$PROJECT_DIR" rev-parse 'HEAD^{tree}')")"
cs_start_wake pat "$cs_start" "$cs_floor_side"
check "start floor: both flags reach the runner as written" "$cs_start $cs_floor_side" \
    "$(flag_value --checkout) $(flag_value --finalize-floor)"

# ============================================================
printf '\n== composed seats: an operator wake runs the gate advisory ==\n'
# ============================================================

# An operator's message skips the gate, but a finalize seat's gate runs
# advisory for its floor and checkout: only those two files count, whatever
# it exits, and nothing is deferred or skipped off it.
cs_adv_floor="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
# cs_op_wake <agent>: a fresh store's operator message to <agent>, one pass;
# set $CS_OUT's files after cs_new_store (cs_op_wake does not reset them).
cs_op_wake() {
    printf 'do it\n' > "$work/body.tmp"
    cs_mid="$("$MAIL" send --from '@operator' --to "@$1" --subject 'operator topic' \
        --body "$work/body.tmp" --hops 8 2>/dev/null)"
    cs_tid="$(thread_of "$cs_mid")"
    once
}
adv_events() { grep -F 'pm advisory-gate ' "$work/once.out" || true; }

cs_new_store
printf '%s\n' "$cs_adv_floor" > "$CS_OUT/floor"
printf '%s' "$cs_start" > "$CS_OUT/checkout"
printf 'l' > "$CS_OUT/size"
cs_op_wake pat
check "advisory: the hook ran with FS_HOOK_ADVISORY=1" "FS_HOOK_ADVISORY=1" \
    "$(grep -x 'FS_HOOK_ADVISORY=1' "$CS_OUT/env-pat")"
contains "advisory: ... and the same inputs as a gate run" "$(cat "$CS_OUT/env-pat")" \
    "FS_HOOK_FINALIZE_FLOOR_FILE=$PM_STATE_DIR/wake-gate."
check "advisory: the floor it wrote is --finalize-floor" "1 $cs_adv_floor" \
    "$(flag_count --finalize-floor) $(flag_value --finalize-floor)"
check "advisory: the checkout it wrote is --checkout" "1 $cs_start" \
    "$(flag_count --checkout) $(flag_value --checkout)"
check "advisory: its size file is ignored" "copus1-ropus1" "$(flag_value --pipeline)"
contains "advisory: the pipeline event shows floor and checkout" "$(pipeline_events)" \
    "size=default requested=- spec=copus1-ropus1 floor=$cs_adv_floor checkout=$cs_start"
check "advisory: one advisory-gate event" \
    "pm advisory-gate thread=${cs_tid:0:8} agent=pat rc=0 floor=$cs_adv_floor checkout=$cs_start" \
    "$(adv_events | sed 's/^.*\(pm advisory-gate \)/\1/')"
cs_env="$(latest_env_for_agent pat)"
check "advisory: the run record keeps the floor, checkout and default row" \
    "$cs_adv_floor $cs_start default" \
    "$(env_val "$cs_env" FINALIZE_FLOOR) $(env_val "$cs_env" CHECKOUT) $(env_val "$cs_env" PIPELINE_SIZE)"
export FORK_SANDBOX_POSTMASTER_RETRY_BACKOFF=0,0
cs_calls_before="$(cs_calls)"
finish_run pat 1
once
: > "$STUB_ARGV_LOG"
once
check "advisory: a retry reuses the floor" "$cs_adv_floor" "$(flag_value --finalize-floor)"
check "advisory: ... and the checkout" "$cs_start" "$(flag_value --checkout)"
check "advisory: ... without running the hook again" "$cs_calls_before" "$(cs_calls)"
unset FORK_SANDBOX_POSTMASTER_RETRY_BACKOFF

cs_new_store
printf '%s\n' "$cs_adv_floor" > "$CS_OUT/floor"
cs_op_wake pak
check "advisory (k8s): the floor it wrote is --finalize-floor" "$cs_adv_floor" \
    "$(flag_value --finalize-floor)"
check "advisory (k8s): a k8s wake" 1 "$(flag_count --k8s)"

# A gate that ignores FS_HOOK_ADVISORY may defer or skip, or fail: the floor
# it wrote still counts, and no verdict is acted on.
for cs_rc in 1 3 7; do
    cs_new_store
    printf '%s\n' "$cs_adv_floor" > "$CS_OUT/floor"
    printf '%s' "$cs_rc" > "$CS_OUT/rc"
    cs_op_wake pat
    check "advisory exit $cs_rc: the wake spawns with the floor" "1 $cs_adv_floor" \
        "$(grep -c -- '----CALL----' "$STUB_ARGV_LOG") $(flag_value --finalize-floor)"
    contains "advisory exit $cs_rc: the event shows rc and floor" "$(adv_events)" \
        "agent=pat rc=$cs_rc floor=$cs_adv_floor checkout=-"
    for cs_ev in "pm defer " "pm skip " "wake-gate-error"; do
        not_contains "advisory exit $cs_rc: no '$cs_ev' event" "$(cat "$work/once.out")" "$cs_ev"
    done
    check "advisory exit $cs_rc: no wake-deferred record" no \
        "$([[ -e "$PM_STATE_DIR/wake-deferred/$cs_tid" ]] && echo yes || echo no)"
done

# Nothing written, a failure or a timeout: the wake as without the run.
cs_new_store
cs_op_wake pat
check "advisory, nothing written: no --finalize-floor or --checkout" "0 0" \
    "$(flag_count --finalize-floor) $(flag_count --checkout)"
contains "advisory, nothing written: the event says so" "$(adv_events)" \
    "agent=pat rc=0 floor=- checkout=-"
check "advisory, nothing written: still the default row" "copus1-ropus1" "$(flag_value --pipeline)"
cs_new_store
printf 'abc' > "$CS_OUT/floor"
printf '9' > "$CS_OUT/rc"
cs_op_wake pat
check "advisory, malformed floor and exit 9: no --finalize-floor, a spawn" "0 1" \
    "$(flag_count --finalize-floor) $(grep -c -- '----CALL----' "$STUB_ARGV_LOG")"
contains "advisory, malformed floor and exit 9: the event" "$(adv_events)" "rc=9 floor=- checkout=-"
# The stub writes its files before it sleeps: a timed-out run's floor and
# checkout are discarded all the same, and nothing is kept for a retry.
cs_new_store
printf '%s\n' "$cs_adv_floor" > "$CS_OUT/floor"
printf '%s' "$cs_start" > "$CS_OUT/checkout"
printf '3' > "$CS_OUT/sleep"
export FORK_SANDBOX_WAKE_GATE_TIMEOUT=1
cs_op_wake pat
unset FORK_SANDBOX_WAKE_GATE_TIMEOUT
check "advisory timeout: the wake spawns, no floor or checkout" "1 0 0" \
    "$(grep -c -- '----CALL----' "$STUB_ARGV_LOG") $(flag_count --finalize-floor) $(flag_count --checkout)"
contains "advisory timeout: the event shows the timeout's status" "$(adv_events)" \
    "agent=pat rc=124 floor=- checkout=-"
cs_env="$(latest_env_for_agent pat)"
check "advisory timeout: the run record keeps no floor or checkout" "|" \
    "$(env_val "$cs_env" FINALIZE_FLOOR)|$(env_val "$cs_env" CHECKOUT)"
cs_new_store
printf '%s\n' "$cs_adv_floor" > "$CS_OUT/floor"
chmod -x "$CS_HOOKS/wake-when.gate"
cs_op_wake pat
chmod +x "$CS_HOOKS/wake-when.gate"
check "advisory, missing hook: the wake spawns, no floor" "1 0" \
    "$(grep -c -- '----CALL----' "$STUB_ARGV_LOG") $(flag_count --finalize-floor)"
contains "advisory, missing hook: the event" "$(adv_events)" "agent=pat rc=missing floor=- checkout=-"
not_contains "advisory, missing hook: no wake-gate-error" "$(cat "$work/once.out")" "wake-gate-error"

# An admitted wake runs the gate as before: no advisory variable or event.
cs_new_store
printf '%s\n' "$cs_adv_floor" > "$CS_OUT/floor"
cs_mid="$(send_msg '@carol' '@pat' 'admitted topic' 'fold it' 8)"
once
not_contains "admitted: the gate gets no FS_HOOK_ADVISORY" "$(cat "$CS_OUT/env-pat")" "FS_HOOK_ADVISORY"
check "admitted: no advisory-gate event" "" "$(adv_events)"
check "admitted: the floor as before" "$cs_adv_floor" "$(flag_value --finalize-floor)"
cs_new_store
printf '%s\n' "$cs_adv_floor" > "$CS_OUT/floor"
printf '1' > "$CS_OUT/rc"
send_msg '@carol' '@pat' 'admitted topic' 'fold it' 8 >/dev/null
once
check "admitted: a defer still defers" 0 "$(grep -c -- '----CALL----' "$STUB_ARGV_LOG")"

# ============================================================
printf '\n== composed seats: seats without pipelines are unchanged ==\n'
# ============================================================

# The whole argv, the gate env's FS_HOOK_ keys and the run record's keys of
# a plain local and a plain k8s seat, exactly (the variable values masked).
cs_argv_shape() {
    last_call | sed -E "s#^$CS_SHAPE_STATE.*#<state>#; s#^/.*/pm-k8s-wake\.[^/]*/#<wake>/#; s#^sbx-mail-[0-9a-f]{8}-#sbx-mail-<t>-#; s#^$PROJECT_DIR\$#<project>#; s#^$FORK_SANDBOX_MAIL_ROOT/#<root>/#"
}
cs_env_keys() { sed 's/=.*//' "$1" | tr '\n' ' '; }

cs_wake alice xs
printf '%s' "$cs_start" > "$CS_OUT/checkout"
CS_SHAPE_STATE="$PM_STATE_DIR"
check "plain local seat: the argv is exactly as before" \
"--branch
sbx-mail-<t>-alice-1
--harness
claude
--network
pinned
--model
opus
--effort
high
--clone-dir
<state>
--thread-dir
<state>
--session-state
<state>
<project>
<state>" "$(cs_argv_shape)"
check "plain local seat: the gate env's keys are as before, plus the checkout file" \
    "FS_HOOK_AGENT FS_HOOK_CHECKOUT_FILE FS_HOOK_EVENT FS_HOOK_EXPORT_FILE FS_HOOK_MAIL_ROOT FS_HOOK_MESSAGE FS_HOOK_MESSAGE_FILE FS_HOOK_REPO FS_HOOK_STATUS_FILE FS_HOOK_THREAD FS_HOOK_UPSTREAM_STATE " \
    "$(cs_env_keys "$CS_OUT/env-alice")"
check "plain local seat: the run record's keys are as before, plus CHECKOUT" \
    "AGENT THREAD TRIGGER RUN_DIR INBOX HARNESS MODEL NETWORK BRANCH RESUMED PENDING_MSGS VIA SPAWNED_AT BACKEND CHECKOUT REVIEW_TARGET ON_SILENCE " \
    "$(cs_env_keys "$(latest_env_for_agent alice)")"
not_contains "plain seat: its gate env has no size file" "$(cat "$CS_OUT/env-alice")" \
    "FS_HOOK_PIPELINE_SIZE_FILE"
not_contains "plain seat: ... and no floor file" "$(cat "$CS_OUT/env-alice")" \
    "FS_HOOK_FINALIZE_FLOOR_FILE"
check "plain seat: no pipeline event" "" "$(pipeline_events)"
for cs_flag in --harness --model --clone-dir; do
    check "plain local seat: $cs_flag is still passed" 1 "$(flag_count "$cs_flag")"
done
for cs_flag in --pipeline --wake-reply --review-brief --finalize-script; do
    check "plain local seat: no $cs_flag" 0 "$(flag_count "$cs_flag")"
done
check "plain local seat: no PIPELINE_SIZE in its record" "" \
    "$(env_val "$(latest_env_for_agent alice)" PIPELINE_SIZE)"
cs_wake karen xs
CS_SHAPE_STATE="$PM_STATE_DIR"
check "plain k8s seat: the argv is exactly as before" \
"--branch
sbx-mail-<t>-karen-1
--harness
claude
--network
pinned
--model
sonnet
--thread-dir
<state>
--k8s
--timeout
14400
--session-state
<state>
--outbox-dir
<wake>/outbox
<project>
<state>" "$(cs_argv_shape)"
check "plain k8s seat: the gate env's keys are as before, plus the checkout file" \
    "FS_HOOK_AGENT FS_HOOK_CHECKOUT_FILE FS_HOOK_EVENT FS_HOOK_EXPORT_FILE FS_HOOK_MAIL_ROOT FS_HOOK_MESSAGE FS_HOOK_MESSAGE_FILE FS_HOOK_REPO FS_HOOK_STATUS_FILE FS_HOOK_THREAD FS_HOOK_UPSTREAM_STATE " \
    "$(cs_env_keys "$CS_OUT/env-karen")"
not_contains "plain k8s seat: its gate env has no size file" "$(cat "$CS_OUT/env-karen")" \
    "FS_HOOK_PIPELINE_SIZE_FILE"
check "plain k8s seat: no pipeline event" "" "$(pipeline_events)"
check "plain k8s seat: --timeout 14400 as before" "14400" "$(flag_value --timeout)"
for cs_flag in --harness --k8s; do
    check "plain k8s seat: $cs_flag is still passed" 1 "$(flag_count "$cs_flag")"
done
for cs_flag in --pipeline --wake-reply; do
    check "plain k8s seat: no $cs_flag" 0 "$(flag_count "$cs_flag")"
done

# ============================================================
printf '\n== plain seats: the gate may pick the start sha ==\n'
# ============================================================

cs_start_wake alice "$cs_start"
check "plain start (local): the gate's sha is the one --checkout" "1 $cs_start" \
    "$(flag_count --checkout) $(flag_value --checkout)"
check "plain start (local): the run record keeps it" "$cs_start" \
    "$(env_val "$(latest_env_for_agent alice)" CHECKOUT)"
contains "plain start (local): a checkout event names it" "$(checkout_events)" \
    "checkout thread=${cs_tid:0:8} agent=alice checkout=$cs_start"
check "plain start (local): still no pipeline event" "" "$(pipeline_events)"
cs_start_wake karen "$cs_start"
check "plain start (k8s): the gate's sha is the one --checkout" "1 $cs_start" \
    "$(flag_count --checkout) $(flag_value --checkout)"
check "plain start (k8s): the run record keeps it" "$cs_start" \
    "$(env_val "$(latest_env_for_agent karen)" CHECKOUT)"
cs_start_wake karen "abc"
check "plain start (k8s): a malformed token keeps today's checkout" 0 "$(flag_count --checkout)"
contains "plain start (k8s): ... and the event shows what was refused" "$(checkout_events)" \
    "checkout thread=${cs_tid:0:8} agent=karen checkout=- checkout_requested=abc"
cs_start_wake karen "$(printf '%040d' 7)"
check "plain start (k8s): a sha the repo does not have keeps today's checkout" 0 "$(flag_count --checkout)"
cs_start_wake karen ""
check "plain start (k8s): no token, no --checkout and no event" "0 " \
    "$(flag_count --checkout) $(checkout_events)"
export FORK_SANDBOX_POSTMASTER_RETRY_BACKOFF=0,0
cs_start_wake alice "$cs_start"
cs_calls_before="$(cs_calls)"
rm -f -- "$CS_OUT/checkout"
finish_run alice 1
once
: > "$STUB_ARGV_LOG"
: > "$work/once.out"
once
check "plain start retry: the retry reuses the admitted sha" "1 $cs_start" \
    "$(flag_count --checkout) $(flag_value --checkout)"
check "plain start retry: the gate is not asked again" "$cs_calls_before" "$(cs_calls)"
unset FORK_SANDBOX_POSTMASTER_RETRY_BACKOFF

# ============================================================
printf '\n== composed seats: a sets seat starts from the target ==\n'
# ============================================================

k8s_rt1_seed
cs_seed_lineage() {
    # $1=agent: a harvested earlier run of the seat on this thread whose
    # branch resolves, so a non-composed `sets` seat would take lineage.
    local rid="cs-lineage-$1-$RANDOM" branch="cs-lineage-$1-$RANDOM"
    mkdir -p -- "$PM_STATE_DIR/runs" "$PM_STATE_DIR/harvested" "$PM_STATE_DIR/seq"
    printf 'AGENT=%s\nBRANCH=%s\nREVIEW_TARGET_SHA=%s\n' "$1" "$branch" "$rt1_sha" \
        > "$PM_STATE_DIR/runs/$rid.env"
    : > "$PM_STATE_DIR/harvested/$rid"
    git -C "$PROJECT_DIR" branch "$branch" >/dev/null 2>&1
    printf '%s\n' "$rid" >> "$PM_STATE_DIR/seq/$cs_tid"
    mkdir -p -- "$PM_STATE_DIR/workspaces/$cs_tid/$1/.git"
}
cs_target_wake() {
    # $1=agent: a fresh thread with a review target and a lineage, then a wake.
    cs_new_store
    printf 'revise\n' > "$work/body.tmp"
    cs_mid="$("$MAIL" send --from '@carol' --to "@$1" --subject 'target topic' \
        --body "$work/body.tmp" --hops 8 --review-target "$rt1_branch:$rt1_sha" 2>/dev/null)"
    cs_tid="$(thread_of "$cs_mid")"
    cs_seed_lineage "$1"
    once
}
cs_target_wake pat
check "sets (local): a composed seat with a lineage checks out the target" \
    "$rt1_sha" "$(flag_value --checkout)"
# The same seat with no target recorded falls back to lineage (k8s seats
# check out lineage by branch; a local seat keeps its clone, so no flag).
cs_new_store
cs_mid="$(send_msg '@carol' '@pat' 'no target' 'x' 8)"
cs_tid="$(thread_of "$cs_mid")"
cs_seed_lineage pat
once
check "sets (local): with no target recorded there is no --checkout" 0 "$(flag_count --checkout)"

# k8s: move `sets` from pat to pak for this case.
sed -i '/^  pat:$/,/^  pam:$/{/review-target: sets/d}' "$FORK_SANDBOX_FLEET_FILE"
sed -i 's/^  pak:$/  pak:\n    review-target: sets/' "$FORK_SANDBOX_FLEET_FILE"
cs_target_wake pak
check "sets (k8s): a composed seat with a lineage checks out the target" \
    "$rt1_sha" "$(flag_value --checkout)"
cs_new_store
cs_mid="$(send_msg '@carol' '@pak' 'no target' 'x' 8)"
cs_tid="$(thread_of "$cs_mid")"
cs_seed_lineage pak
cs_lineage_branch="$(sed -n 's/^BRANCH=//p' "$PM_STATE_DIR"/runs/cs-lineage-pak-*.env)"
once
check "sets (k8s): with no target recorded, lineage" "$cs_lineage_branch" "$(flag_value --checkout)"

# ============================================================
printf '\n== composed seats: a refused finalize holds the wake ==\n'
# ============================================================

# `sets` back on pat (local) for the harvest cases.
sed -i '/^  pak:$/,/^  pag:$/{/review-target: sets/d}' "$FORK_SANDBOX_FLEET_FILE"
sed -i 's/^  pat:$/  pat:\n    review-target: sets/' "$FORK_SANDBOX_FLEET_FILE"
msg_count() { find "$FORK_SANDBOX_MAIL_ROOT/threads/$1" -name '*.msg' | wc -l; }
# fin_wake <summary-json>: a pat wake that ends with exit-code 1 (0 when
# the summary's finalize did not fail), a reply in its outbox and the
# given summary.json, then one harvest pass.
fin_wake() {
    cs_new_store
    [[ -z "${FIN_FLOOR:-}" ]] || printf '%s\n' "$FIN_FLOOR" > "$CS_OUT/floor"
    cs_mid="$(send_msg '@carol' '@pat' 'finalize topic' 'fold it' 8)"
    cs_tid="$(thread_of "$cs_mid")"
    once
    fin_env="$(live_env_for_agent pat)"
    fin_rid="$(basename -- "$fin_env" .env)"
    fin_run_dir="$(env_val "$fin_env" RUN_DIR)"
    mkdir -p -- "$fin_run_dir/outbox"
    printf '\nFolded and ready.\n' > "$fin_run_dir/outbox/mail-1.md"
    printf '%s\n' "$2" > "$fin_run_dir/exit-code"
    printf '%s\n' "$1" > "$fin_run_dir/summary.json"
    fin_msgs_before="$(msg_count "$cs_tid")"
    : > "$work/once.out"
    : > "$STUB_ARGV_LOG"
    once
}
fin_wake '{"finalize":{"ended":"failed","detail":"the script exited 1","exit":1}}' 1
check "refused: no reply is posted" "$fin_msgs_before" "$(msg_count "$cs_tid")"
check "refused: the reply stays in the outbox" "yes" \
    "$([[ -f "$fin_run_dir/outbox/mail-1.md" ]] && echo yes)"
check "refused: no retry is scheduled" "no" \
    "$([[ -e "$PM_STATE_DIR/retries/$cs_tid/pat" ]] && echo yes || echo no)"
check "refused: the run is harvested" "yes" \
    "$([[ -e "$PM_STATE_DIR/harvested/$fin_rid" ]] && echo yes)"
check "refused: the thread is flagged with exit and reason" \
    "finalize refused for pat (run $fin_rid): exit=1 the script exited 1" \
    "$(cat "$PM_STATE_DIR/needs-operator/$cs_tid" 2>/dev/null)"
contains "refused: the flag journal records the finalize-refused keyword" \
    "$(cat "$PM_STATE_DIR/needs-operator-journal/$cs_tid" 2>/dev/null)" "finalize-refused"
contains "refused: the finalize event carries exit and reason" "$(cat "$work/once.out")" \
    "pm finalize thread=${cs_tid:0:8} agent=pat run=$fin_rid outcome=refused exit=1 reason=the script exited 1"
check "refused (exit 1): the hold is recorded, with no retry run" "$fin_rid|$cs_mid|1|-||" \
    "$(for k in HELD_RUN TRIGGER EXIT RETRY_RUN PENDING; do printf '%s|' "$(env_val "$PM_STATE_DIR/finalize-held/$cs_tid/pat" "$k")"; done)"
export FORK_SANDBOX_POSTMASTER_RETRY_BACKOFF=0,0
once
once
check "refused (exit 1): no later pass wakes the seat" 0 "$(grep -c -- '----CALL----' "$STUB_ARGV_LOG")"
unset FORK_SANDBOX_POSTMASTER_RETRY_BACKOFF

fin_wake '{"finalize":{"ended":"failed","detail":"tree differs","exit":null}}' 1
check "refused (runner): exit=- in the flag" \
    "finalize refused for pat (run $fin_rid): exit=- tree differs" \
    "$(cat "$PM_STATE_DIR/needs-operator/$cs_tid" 2>/dev/null)"
contains "refused (runner): exit=- in the event" "$(cat "$work/once.out")" \
    "outcome=refused exit=- reason=tree differs"
export FORK_SANDBOX_POSTMASTER_RETRY_BACKOFF=0,0
once
once
check "refused (runner): held with no retry, and no pass wakes the seat" "-|0" \
    "$(env_val "$PM_STATE_DIR/finalize-held/$cs_tid/pat" RETRY_RUN)|$(grep -c -- '----CALL----' "$STUB_ARGV_LOG")"
unset FORK_SANDBOX_POSTMASTER_RETRY_BACKOFF

# The script's own first stderr line is the reason when it exited with a
# status; a runner refusal keeps its detail even beside one.
fin_wake '{"finalize":{"ended":"failed","detail":"the script exited 1","exit":1,"stderr_line":"reply must name abc123"}}' 1
check "reason: a script's stderr line is the flag's reason" \
    "finalize refused for pat (run $fin_rid): exit=1 reply must name abc123" \
    "$(cat "$PM_STATE_DIR/needs-operator/$cs_tid" 2>/dev/null)"
contains "reason: ... and the event's" "$(cat "$work/once.out")" \
    "outcome=refused exit=1 reason=reply must name abc123"
fin_wake '{"finalize":{"ended":"failed","detail":"tree differs","exit":null,"stderr_line":"not this"}}' 1
check "reason: a runner refusal keeps its own detail" \
    "finalize refused for pat (run $fin_rid): exit=- tree differs" \
    "$(cat "$PM_STATE_DIR/needs-operator/$cs_tid" 2>/dev/null)"

fin_wake '{"finalize":{"ended":"skipped","detail":"no commits above the base","exit":null}}' 0
check "skipped: the reply is posted as usual" "$(( fin_msgs_before + 1 ))" "$(msg_count "$cs_tid")"
not_contains "skipped: no finalize event" "$(cat "$work/once.out")" "pm finalize "

# A finalize that ran: the published head is the squashed one, and a sets
# seat's Version: reply stamps it as the target.
cs_new_store
printf 'revise\n' > "$work/body.tmp"
cs_mid="$("$MAIL" send --from '@carol' --to '@pat' --subject 'squash topic' \
    --body "$work/body.tmp" --hops 8 --review-target "$rt1_branch:$rt1_sha" 2>/dev/null)"
cs_tid="$(thread_of "$cs_mid")"
once
fin_env="$(live_env_for_agent pat)"
fin_run_dir="$(env_val "$fin_env" RUN_DIR)"
fin_branch="$(env_val "$fin_env" BRANCH)"
fin_sq="$(git -C "$PROJECT_DIR" -c user.email=test@example.com -c user.name=test \
    commit-tree "$(git -C "$PROJECT_DIR" rev-parse "$rt1_sha^{tree}")" -p "$rt1_sha" -m 'squashed fix')"
git -C "$PROJECT_DIR" update-ref "refs/heads/$fin_branch" "$fin_sq"
mkdir -p -- "$fin_run_dir/outbox"
printf 'Version: 2\n\nSquashed and ready.\n' > "$fin_run_dir/outbox/mail-1.md"
printf '0\n' > "$fin_run_dir/exit-code"
printf '{"finalize":{"ended":"ran","detail":null,"exit":0,"head_after":"%s"}}\n' "$fin_sq" \
    > "$fin_run_dir/summary.json"
once
fin_posted=""
for f in "$FORK_SANDBOX_MAIL_ROOT/threads/$cs_tid"/*.msg; do
    grep -qF 'Squashed and ready.' "$f" && fin_posted="$f"
done
check "ran: the reply is posted" "yes" "$([[ -n "$fin_posted" ]] && echo yes)"
check "ran: X-Review-Target-Set names the squashed head" "$fin_branch $fin_sq" \
    "$( [[ -n "$fin_posted" ]] && header_of_file "$fin_posted" X-Review-Target-Set)"
check "ran: the thread's review target moves to it" "$fin_sq" \
    "$(env_val "$PM_STATE_DIR/review-target/$cs_tid.env" SHA)"

# ============================================================
printf '\n== composed seats: exit 2 gets one cover-only retry ==\n'
# ============================================================

# The held wake's base and reviewed head, real commits in the project repo.
cov_base="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
cov_head="$(git -C "$PROJECT_DIR" -c user.email=test@example.com -c user.name=test \
    commit-tree -p "$cov_base" -m 'reviewed work' "$(git -C "$PROJECT_DIR" rev-parse "$cov_base^{tree}")")"
# cov_sum <exit|null> [stderr-line]: a summary whose finalize failed so.
cov_sum() {
    jq -cn --arg base "$cov_base" --arg head "$cov_head" --argjson exit "$1" --arg line "${2:-}" \
        '{base_sha: $base, finalize: {ended: "failed", exit: $exit, head_before: $head,
          detail: (if $exit == null then "tree differs" else "the script exited \($exit)" end),
          stderr_line: (if $line == "" then null else $line end)}}'
}
# cov_finish <exit-code> <summary-json> [reply]: ends the live cover run.
cov_finish() {
    local env_f rd
    env_f="$(live_env_for_agent pat)"
    rd="$(env_val "$env_f" RUN_DIR)"
    mkdir -p -- "$rd/outbox"
    [[ -z "${3:-}" ]] || printf '\n%s\n' "$3" > "$rd/outbox/mail-1.md"
    printf '%s\n' "$1" > "$rd/exit-code"
    printf '%s\n' "$2" > "$rd/summary.json"
}
cov_hold() { printf '%s/finalize-held/%s/%s' "$PM_STATE_DIR" "$1" "$2"; }
cov_calls() { grep -c -- '----CALL----' "$STUB_ARGV_LOG"; }
posted_with() {
    local f
    for f in "$FORK_SANDBOX_MAIL_ROOT/threads/$cs_tid"/*.msg; do
        grep -qF -- "$1" "$f" && { printf yes; return 0; }
    done
    printf no
}

FIN_FLOOR="$cov_base" fin_wake "$(cov_sum 2 'reply must say abc')" 1
check "cover: exactly one retry is spawned at the refusal's harvest" 1 "$(cov_calls)"
check "cover: one code step, the first of the default row" "copus1" "$(flag_value --pipeline)"
check "cover: it starts from the held head" "1 $cov_head" "$(flag_count --checkout) $(flag_value --checkout)"
check "cover: the held wake's base is the run's base" "$cov_base" "$(flag_value --cover-only)"
check "cover: the held wake's floor" "$cov_base" "$(flag_value --finalize-floor)"
check "cover: the seat's finalize script" "$FORK_SANDBOX_PERSONAS_DIR/pat-finalize.sh" \
    "$(flag_value --finalize-script)"
for cs_flag in --wake-reply --review-brief --session-state --resume-session --session-id --refresh-at; do
    check "cover: no $cs_flag" 0 "$(flag_count "$cs_flag")"
done
cov_env="$(live_env_for_agent pat)"
cov_rid="$(basename -- "$cov_env" .env)"
check "cover: its record is a cover retry of the held run, on the held trigger" \
    "cover $fin_rid $cs_mid" \
    "$(env_val "$cov_env" RETRY_KIND) $(env_val "$cov_env" RETRY_OF) $(env_val "$cov_env" TRIGGER)"
check "cover: the hold names the retry" "$fin_rid|2|$cov_rid" \
    "$(env_val "$(cov_hold "$cs_tid" pat)" HELD_RUN)|$(env_val "$(cov_hold "$cs_tid" pat)" EXIT)|$(env_val "$(cov_hold "$cs_tid" pat)" RETRY_RUN)"
check "cover: the held reply is not posted" "no" "$(posted_with 'Folded and ready.')"
check "cover: it lists no snapshot ids" "no" \
    "$([[ -e "$PM_STATE_DIR/wake-threads/$cov_rid.message-ids" ]] && echo yes || echo no)"
cov_handoff="$(cat "$(last_call | tail -n 1)" 2>/dev/null)"
contains "cover handoff: the held reply, verbatim" "$cov_handoff" "Folded and ready."
contains "cover handoff: the refusal's exit and stderr line" "$cov_handoff" \
    "Finalize's refusal: exit=2 reply must say abc"
contains "cover handoff: the range the reply must describe" "$cov_handoff" "$cov_base..$cov_head"
contains "cover handoff: change nothing" "$cov_handoff" "Change nothing in the"
export FORK_SANDBOX_POSTMASTER_RETRY_BACKOFF=0,0
: > "$STUB_ARGV_LOG"
once
check "cover: no second retry while the first runs" 0 "$(cov_calls)"

# Mail while the retry runs is pended on it, not delivered live.
cov_new="$(reply_msg '@carol' "$cs_mid" 'one more thing')"
once
contains "cover: new mail is pending on the retry" "$(env_val "$cov_env" PENDING_MSGS)" "$cov_new"
check "cover: ... and not delivered into it" "" \
    "$(find "$(env_val "$cov_env" RUN_DIR)/inbox" -type f 2>/dev/null)"
check "cover: ... and wakes nothing" 0 "$(cov_calls)"

# A retry whose finalize ran releases the hold and posts its reply; the
# pending message is followed up under the normal rule.
cov_finish 0 "{\"base_sha\":\"$cov_base\",\"finalize\":{\"ended\":\"ran\",\"exit\":0}}" 'Rewritten cover.'
: > "$work/once.out"
once
check "released: the retry's reply is posted" "yes" "$(posted_with 'Rewritten cover.')"
check "released: the held reply never is" "no" "$(posted_with 'Folded and ready.')"
check "released: the hold is gone" "no" "$([[ -e "$(cov_hold "$cs_tid" pat)" ]] && echo yes || echo no)"
contains "released: the event names the retry and the held run" "$(cat "$work/once.out")" \
    "pm finalize thread=${cs_tid:0:8} agent=pat run=$cov_rid outcome=released held=$fin_rid"
contains "released: the finalize-refused flag stays for the operator" \
    "$(cat "$PM_STATE_DIR/needs-operator/$cs_tid" 2>/dev/null)" "finalize refused for pat (run $fin_rid)"
check "released: the pending mail is followed up, once" 1 "$(cov_calls)"
check "released: ... as an ordinary wake on that message" "$cov_new|" \
    "$(env_val "$(live_env_for_agent pat)" TRIGGER)|$(env_val "$(live_env_for_agent pat)" RETRY_KIND)"

# A retry whose own finalize fails again, or whose leg changed the branch,
# stays held: nothing posted, no further retry, no wake.
for cov_case in "refused-again:1:$(cov_sum 2 'still wrong')" \
    "guard:1:{\"base_sha\":\"$cov_base\",\"finalize\":{\"ended\":\"skipped\",\"detail\":\"cover-only: the leg moved HEAD\",\"exit\":null}}"; do
    cov_label="${cov_case%%:*}" cov_rest="${cov_case#*:}"
    fin_wake "$(cov_sum 2)" 1
    cov_rid="$(basename -- "$(live_env_for_agent pat)" .env)"
    cov_finish "${cov_rest%%:*}" "${cov_rest#*:}" 'Second try.'
    : > "$STUB_ARGV_LOG"
    once
    once
    check "cover $cov_label: no further run" 0 "$(cov_calls)"
    check "cover $cov_label: nothing posted" "no|no" "$(posted_with 'Second try.')|$(posted_with 'Folded and ready.')"
    check "cover $cov_label: the hold stands, its retry spent" "$fin_rid|$cov_rid" \
        "$(env_val "$(cov_hold "$cs_tid" pat)" HELD_RUN)|$(env_val "$(cov_hold "$cs_tid" pat)" RETRY_RUN)"
    check "cover $cov_label: no on-failure retry" "no" \
        "$([[ -e "$PM_STATE_DIR/retries/$cs_tid/pat" ]] && echo yes || echo no)"
done

# A retry whose finalize ran but whose reply is malformed posts nothing,
# so it must not release the hold: it stays held, flagged with the reason,
# and nothing more runs.
fin_wake "$(cov_sum 2 'reply must say abc')" 1
cov_rid="$(basename -- "$(live_env_for_agent pat)" .env)"
cov_rd="$(env_val "$(live_env_for_agent pat)" RUN_DIR)"
mkdir -p -- "$cov_rd/outbox"
printf 'Reply-To-Id: new\n\nno address\n' > "$cov_rd/outbox/mail-1.md"
printf '0\n' > "$cov_rd/exit-code"
printf '{"base_sha":"%s","finalize":{"ended":"ran","exit":0}}\n' "$cov_base" > "$cov_rd/summary.json"
: > "$STUB_ARGV_LOG"
: > "$work/once.out"
once
cov_out="$(cat "$work/once.out")"
once
check "cover malformed: no further run" 0 "$(cov_calls)"
check "cover malformed: nothing posted" "no|no" "$(posted_with 'no address')|$(posted_with 'Folded and ready.')"
check "cover malformed: the hold stands, its retry spent" "$fin_rid|$cov_rid" \
    "$(env_val "$(cov_hold "$cs_tid" pat)" HELD_RUN)|$(env_val "$(cov_hold "$cs_tid" pat)" RETRY_RUN)"
not_contains "cover malformed: no release event" "$cov_out" "outcome=released"
contains "cover malformed: a held event instead" "$cov_out" \
    "pm finalize thread=${cs_tid:0:8} agent=pat run=$cov_rid outcome=held held=$fin_rid reason=reply-not-posted"
contains "cover malformed: the thread is flagged finalize-refused, naming the malformed reply" \
    "$(cat "$PM_STATE_DIR/needs-operator/$cs_tid" 2>/dev/null)" \
    "finalize refused for pat (run $fin_rid): exit=2 cover retry $cov_rid posted nothing: malformed reply file mail-1.md"
contains "cover malformed: ... and the hold's reason says so" \
    "$(env_val "$(cov_hold "$cs_tid" pat)" REASON)" "cover retry $cov_rid posted nothing: malformed reply file"

# A retry whose finalize ran (exit 0) but whose leg wrote no reply at all
# posts nothing either: the hold stands, its reason says so.
fin_wake "$(cov_sum 2 'reply must say abc')" 1
cov_rid="$(basename -- "$(live_env_for_agent pat)" .env)"
cov_finish 0 "{\"base_sha\":\"$cov_base\",\"finalize\":{\"ended\":\"ran\",\"exit\":0}}"
: > "$STUB_ARGV_LOG"
: > "$work/once.out"
once
cov_out="$(cat "$work/once.out")"
once
check "cover no reply: no further run" 0 "$(cov_calls)"
check "cover no reply: the hold stands, its retry spent" "$fin_rid|$cov_rid" \
    "$(env_val "$(cov_hold "$cs_tid" pat)" HELD_RUN)|$(env_val "$(cov_hold "$cs_tid" pat)" RETRY_RUN)"
not_contains "cover no reply: no release event" "$cov_out" "outcome=released"
contains "cover no reply: a held event instead" "$cov_out" \
    "pm finalize thread=${cs_tid:0:8} agent=pat run=$cov_rid outcome=held held=$fin_rid reason=reply-not-posted"
contains "cover no reply: the flag names it" \
    "$(cat "$PM_STATE_DIR/needs-operator/$cs_tid" 2>/dev/null)" \
    "finalize refused for pat (run $fin_rid): exit=2 cover retry $cov_rid posted nothing: it wrote no reply"

# The postmaster died after writing an exit-2 hold and before spawning its
# retry (RETRY_RUN still empty): the next pass spawns it, once.
fin_wake "$(cov_sum 1)" 1
cov_sum 2 'reply must say abc' > "$fin_run_dir/summary.json"
sed -i 's/^EXIT=.*/EXIT=2/; s/^RETRY_RUN=.*/RETRY_RUN=/; s/^REASON=.*/REASON=reply must say abc/' \
    "$(cov_hold "$cs_tid" pat)"
: > "$STUB_ARGV_LOG"
once
cov_rid="$(basename -- "$(live_env_for_agent pat)" .env)"
check "missed cover: the next pass spawns the owed retry" "1|copus1|$cov_head" \
    "$(cov_calls)|$(flag_value --pipeline)|$(flag_value --checkout)"
check "missed cover: ... a cover retry of the held run" "cover $fin_rid" \
    "$(env_val "$PM_STATE_DIR/runs/$cov_rid.env" RETRY_KIND) $(env_val "$PM_STATE_DIR/runs/$cov_rid.env" RETRY_OF)"
check "missed cover: the hold names it" "$cov_rid" "$(env_val "$(cov_hold "$cs_tid" pat)" RETRY_RUN)"
contains "missed cover: its handoff carries the refusal" "$(cat "$(last_call | tail -n 1)" 2>/dev/null)" \
    "Finalize's refusal: exit=2 reply must say abc"
cov_finish 1 "$(cov_sum 2 'still wrong')" 'Second try.'
: > "$STUB_ARGV_LOG"
once
once
check "missed cover: one retry total, no second" "0|$cov_rid" \
    "$(cov_calls)|$(env_val "$(cov_hold "$cs_tid" pat)" RETRY_RUN)"

# A held seat does not wake on new mail; the operator's `unflag` drops the
# hold (the held run dir untouched) and the next pass follows the mail up.
fin_wake "$(cov_sum 1)" 1
cov_held_dir="$fin_run_dir"
cov_sum_before="$(find "$cov_held_dir" -type f -exec sha256sum {} + | sort)"
cov_new="$(reply_msg '@carol' "$cs_mid" 'are you there')"
: > "$work/once.out"
once
check "held: new mail does not wake the seat" 0 "$(cov_calls)"
contains "held: ... the spawn is refused as finalize-held" "$(cat "$work/once.out")" \
    "pm refuse thread=${cs_tid:0:8} agent=pat reason=finalize-held"
check "held: ... and the message waits on the hold" "$cov_new" \
    "$(env_val "$(cov_hold "$cs_tid" pat)" PENDING)"
printf 'carry on\n' > "$work/body.tmp"
"$MAIL" reply --from '@operator' --reply-to "$cs_mid" --to '@pat' --body "$work/body.tmp" >/dev/null 2>&1
once
check "held: operator mail does not drop the hold or wake the seat" "yes|0" \
    "$([[ -e "$(cov_hold "$cs_tid" pat)" ]] && echo yes)|$(cov_calls)"
"$postmaster" unflag "$cs_tid" >/dev/null 2>&1
: > "$work/once.out"
once
contains "unflag: the hold is dropped" "$(cat "$work/once.out")" \
    "pm finalize thread=${cs_tid:0:8} agent=pat run=- outcome=dropped held=$fin_rid"
check "unflag: no record is left" "" "$(ls -A "$PM_STATE_DIR/finalize-held/$cs_tid" 2>/dev/null)"
check "unflag: the held run dir is untouched" "$cov_sum_before" \
    "$(find "$cov_held_dir" -type f -exec sha256sum {} + | sort)"
check "unflag: the newest pending message is followed up, once" 1 "$(cov_calls)"
contains "unflag: ... as an ordinary wake" "$(env_val "$(live_env_for_agent pat)" TRIGGER)" "$(env_val "$(cov_hold "$cs_tid" pat)" PENDING)"
check "unflag: ... not a cover retry" "" "$(env_val "$(live_env_for_agent pat)" RETRY_KIND)"
unset FORK_SANDBOX_POSTMASTER_RETRY_BACKOFF

# A seat without finalize: a refusal recorded for it writes no hold and no
# cover-only retry, exactly as before.
cs_new_store
cs_mid="$(send_msg '@carol' '@pam' 'no finalize' 'x' 8)"
cs_tid="$(thread_of "$cs_mid")"
once
cov_pam_dir="$(env_val "$(live_env_for_agent pam)" RUN_DIR)"
printf '1\n' > "$cov_pam_dir/exit-code"
cov_sum 2 > "$cov_pam_dir/summary.json"
: > "$STUB_ARGV_LOG"
once
once
check "no finalize: no hold record" "no" "$([[ -e "$PM_STATE_DIR/finalize-held" ]] && echo yes || echo no)"
check "no finalize: no cover-only retry" 0 "$(cov_calls)"

# k8s: the same on pak, whose wakes harvest in the pass after they start.
cov_k8s_sum="$CS_OUT/k8s-summary.json"
cov_sum 2 'k8s reply is stale' > "$cov_k8s_sum"
cs_new_store
cs_mid="$(send_msg '@carol' '@pak' 'k8s cover' 'fold it' 8)"
cs_tid="$(thread_of "$cs_mid")"
STUB_K8S_EXIT=1 STUB_K8S_SUMMARY_JSON="$cov_k8s_sum" once
cov_k8s_held="$(env_val "$(cov_hold "$cs_tid" pak)" HELD_RUN)"
check "k8s cover: the original wake and one retry" 2 "$(cov_calls)"
check "k8s cover: the retry is a cover-only run from the held head" "copus1 $cov_head $cov_base" \
    "$(flag_value --pipeline) $(flag_value --checkout) $(flag_value --cover-only)"
check "k8s cover: ... with no --wake-reply" 0 "$(flag_count --wake-reply)"
cov_rid="$(env_val "$(cov_hold "$cs_tid" pak)" RETRY_RUN)"
check "k8s cover: the hold names it" "cover $cov_k8s_held" \
    "$(env_val "$PM_STATE_DIR/runs/$cov_rid.env" RETRY_KIND) $(env_val "$PM_STATE_DIR/runs/$cov_rid.env" RETRY_OF)"
# The retry ran with the same stub, so its own finalize refused too: held.
: > "$STUB_ARGV_LOG"
once
once
check "k8s cover: a second refusal stays held, no further run" "0|$cov_rid" \
    "$(cov_calls)|$(env_val "$(cov_hold "$cs_tid" pak)" RETRY_RUN)"
check "k8s cover: nothing posted" "no" "$(posted_with 'hello from k8s stub')"
cov_new="$(reply_msg '@carol' "$cs_mid" 'k8s ping')"
once
check "k8s held: new mail does not wake the seat" "0|$cov_new" \
    "$(cov_calls)|$(env_val "$(cov_hold "$cs_tid" pak)" PENDING)"
# A released k8s retry: the retry's wake dir is rewritten before its harvest.
cs_new_store
cs_mid="$(send_msg '@carol' '@pak' 'k8s release' 'fold it' 8)"
cs_tid="$(thread_of "$cs_mid")"
STUB_K8S_EXIT=1 STUB_K8S_SUMMARY_JSON="$cov_k8s_sum" STUB_K8S_NO_REPLY=1 once
cov_rid="$(env_val "$(cov_hold "$cs_tid" pak)" RETRY_RUN)"
cov_k8s_rd="$(env_val "$PM_STATE_DIR/runs/$cov_rid.env" RUN_DIR)"
mkdir -p -- "$cov_k8s_rd/outbox"
printf '\nk8s rewritten cover.\n' > "$cov_k8s_rd/outbox/mail-1.md"
printf '0\n' > "$cov_k8s_rd/exit-code"
printf '{"base_sha":"%s","finalize":{"ended":"ran","exit":0}}\n' "$cov_base" > "$cov_k8s_rd/summary.json"
: > "$work/once.out"
once
check "k8s released: the retry's reply is posted" "yes" "$(posted_with 'k8s rewritten cover.')"
contains "k8s released: the event" "$(cat "$work/once.out")" "agent=pak run=$cov_rid outcome=released"
check "k8s released: the hold is gone" "no" "$([[ -e "$(cov_hold "$cs_tid" pak)" ]] && echo yes || echo no)"

# ============================================================
printf '\n== composed seats: a dead review leg keeps the wake from posting ==\n'
# ============================================================

dead_sum='{"exit_code":0,"base_sha":null,"finalize":{"ended":"skipped","detail":"step 2 (review) died: harness-error","exit":null},"dead_step":{"step":2,"action":"review","ended":"harness-error","detail":"the review leg of iteration 1 exited 1"}}'
export FORK_SANDBOX_POSTMASTER_RETRY_BACKOFF=0,0
fin_wake "$dead_sum" 0
check "dead review: the reply is not posted" "$fin_msgs_before|no" \
    "$(msg_count "$cs_tid")|$(posted_with 'Folded and ready.')"
check "dead review: the thread is flagged with the step" \
    "wake for pat review step 2 died (run $fin_rid): harness-error" \
    "$(cat "$PM_STATE_DIR/needs-operator/$cs_tid" 2>/dev/null)"
contains "dead review: the journal keyword is dead-review" \
    "$(cat "$PM_STATE_DIR/needs-operator-journal/$cs_tid" 2>/dev/null)" "dead-review"
check "dead review: the on-failure retry is scheduled, no hold" "pending|no" \
    "$(env_val "$PM_STATE_DIR/retries/$cs_tid/pat" STATE)|$([[ -e "$PM_STATE_DIR/finalize-held/$cs_tid" ]] && echo yes || echo no)"
: > "$STUB_ARGV_LOG"
once
check "dead review: the retry runs the same composed wake again" "1|copus1-ropus1|1" \
    "$(cov_calls)|$(flag_value --pipeline)|$(flag_count --wake-reply)"
check "dead review: ... as a failure retry" "failed $fin_rid" \
    "$(env_val "$(live_env_for_agent pat)" RETRY_KIND) $(env_val "$(live_env_for_agent pat)" RETRY_OF)"
dead_retry_rid="$(basename -- "$(live_env_for_agent pat)" .env)"
cov_finish 0 '{"exit_code":0,"finalize":{"ended":"skipped","detail":"no commits above the base","exit":null}}' 'Retried and reviewed.'
: > "$work/once.out"
once
check "dead review: the retry's reply is posted" "yes" "$(posted_with 'Retried and reviewed.')"
check "dead review: ... and its success clears the dead-review flag" "no" \
    "$([[ -e "$PM_STATE_DIR/needs-operator/$cs_tid" ]] && echo yes || echo no)"
contains "dead review: ... with a flag-clear event" "$(cat "$work/once.out")" \
    "pm flag-clear thread=${cs_tid:0:8} agent=pat reason=dead-review run=$fin_rid by=$dead_retry_rid"
# A dead step on a non-zero exit is the same dead review, not a crash.
fin_wake "${dead_sum/\"exit_code\":0/\"exit_code\":1}" 1
check "dead review (exit 1): flagged as a dead review" \
    "wake for pat review step 2 died (run $fin_rid): harness-error" \
    "$(cat "$PM_STATE_DIR/needs-operator/$cs_tid" 2>/dev/null)"

# pam: composed, no finalize.
cs_new_store
cs_mid="$(send_msg '@carol' '@pam' 'dead pam' 'x' 8)"
cs_tid="$(thread_of "$cs_mid")"
once
dead_rd="$(env_val "$(live_env_for_agent pam)" RUN_DIR)"
printf '\nPam reply.\n' > "$dead_rd/outbox/mail-1.md"
printf '0\n' > "$dead_rd/exit-code"
printf '{"exit_code":0,"dead_step":{"step":2,"action":"review","ended":"harness-error"}}\n' > "$dead_rd/summary.json"
once
check "dead review (no finalize): not posted, retry scheduled" "no|pending" \
    "$(posted_with 'Pam reply.')|$(env_val "$PM_STATE_DIR/retries/$cs_tid/pam" STATE)"

# k8s: pak, its summary through the stub.
cov_k8s_dead="$CS_OUT/k8s-dead.json"
printf '%s\n' "$dead_sum" > "$cov_k8s_dead"
cs_new_store
cs_mid="$(send_msg '@carol' '@pak' 'dead k8s' 'x' 8)"
cs_tid="$(thread_of "$cs_mid")"
STUB_K8S_SUMMARY_JSON="$cov_k8s_dead" once
[[ -e "$PM_STATE_DIR/retries/$cs_tid/pak" ]] || STUB_K8S_SUMMARY_JSON="$cov_k8s_dead" once
check "dead review (k8s): not posted" "no" "$(posted_with 'hello from k8s stub')"
check "dead review (k8s): flagged and retried" "dead-review|pending" \
    "$(awk -F'\t' 'END{print $3}' "$PM_STATE_DIR/needs-operator-journal/$cs_tid" 2>/dev/null)|$(env_val "$PM_STATE_DIR/retries/$cs_tid/pak" STATE)"

# A preset seat's wake with the same record harvests exactly as before.
cs_new_store
cs_mid="$(send_msg '@carol' '@gina' 'dead preset' 'x' 8)"
cs_tid="$(thread_of "$cs_mid")"
once
dead_rd="$(env_val "$(live_env_for_agent gina)" RUN_DIR)"
printf '\nGina reply.\n' > "$dead_rd/outbox/mail-1.md"
printf '0\n' > "$dead_rd/exit-code"
printf '{"session_id":null,"dead_step":{"step":2,"action":"review","ended":"harness-error"}}\n' > "$dead_rd/summary.json"
once
check "preset seat: a dead review leg still posts as before" "yes" "$(posted_with 'Gina reply.')"
check "preset seat: ... with no flag and no retry" "no|no" \
    "$([[ -e "$PM_STATE_DIR/needs-operator/$cs_tid" ]] && echo yes || echo no)|$([[ -e "$PM_STATE_DIR/retries/$cs_tid/gina" ]] && echo yes || echo no)"
unset FORK_SANDBOX_POSTMASTER_RETRY_BACKOFF

# ============================================================
printf '\n== composed seats: a stale dropped marker leaves a newer hold alone ==\n'
# ============================================================

# R1 is held; `unflag` drops it; the operator's reply wakes the seat as R2
# before the marker is retired; R2 refuses too and writes its own hold H2
# at the same path. The pass that retires R1's marker must leave H2.
export FORK_SANDBOX_POSTMASTER_RETRY_BACKOFF=0,0
fin_wake "$(cov_sum 1)" 1
st_r1="$fin_rid"
"$postmaster" unflag "$cs_tid" >/dev/null 2>&1
printf 'try again\n' > "$work/body.tmp"
"$MAIL" reply --from '@operator' --reply-to "$cs_mid" --to '@pat' --body "$work/body.tmp" >/dev/null 2>&1
: > "$STUB_ARGV_LOG"
once
st_r2="$(basename -- "$(live_env_for_agent pat)" .env)"
check "stale marker setup: the operator's reply wakes the seat as a new run" "1|yes" \
    "$(cov_calls)|$([[ -n "$st_r2" && "$st_r2" != "$st_r1" ]] && echo yes)"
check "stale marker setup: ... while R1's marker still stands" "yes" \
    "$([[ -f "$PM_STATE_DIR/finalize-held/$cs_tid/.dropped.pat" ]] && echo yes)"
cov_finish 1 "$(cov_sum 1)" 'R2 reply.'
once
check "stale marker setup: R2's refusal writes its own hold" "$st_r2" \
    "$(env_val "$(cov_hold "$cs_tid" pat)" HELD_RUN)"
: > "$work/once.out"
once
contains "stale marker: R1's marker is retired" "$(cat "$work/once.out")" \
    "pm finalize thread=${cs_tid:0:8} agent=pat run=- outcome=dropped held=$st_r1"
check "stale marker: ... and H2 survives it" "$st_r2" "$(env_val "$(cov_hold "$cs_tid" pat)" HELD_RUN)"
: > "$STUB_ARGV_LOG"
st_new="$(reply_msg '@carol' "$cs_mid" 'still there?')"
once
check "stale marker: new mail is pended on H2, not woken" "0|$st_new" \
    "$(cov_calls)|$(env_val "$(cov_hold "$cs_tid" pat)" PENDING)"
"$postmaster" unflag "$cs_tid" >/dev/null 2>&1
: > "$work/once.out"
once
contains "stale marker: H2's own drop retires it" "$(cat "$work/once.out")" \
    "pm finalize thread=${cs_tid:0:8} agent=pat run=- outcome=dropped held=$st_r2"
check "stale marker: ... and its pending mail is followed up, once" "1|$st_new" \
    "$(cov_calls)|$(env_val "$(live_env_for_agent pat)" TRIGGER)"
unset FORK_SANDBOX_POSTMASTER_RETRY_BACKOFF

# ============================================================
printf '\n== composed seats: a standing hold keeps its flag ==\n'
# ============================================================

fin_wake "$(cov_sum 1 'reply must name the fold')" 1
fl_reason="finalize refused for pat (run $fin_rid): exit=1 reply must name the fold"
fl_cur() { cat "$PM_STATE_DIR/needs-operator/$cs_tid" 2>/dev/null; }
check "flag: the refusal flags the thread" "$fl_reason" "$(fl_cur)"
check "flag: the hold records the reason" "reply must name the fold" \
    "$(env_val "$(cov_hold "$cs_tid" pat)" REASON)"
printf 'any news?\n' > "$work/body.tmp"
"$MAIL" reply --from '@operator' --reply-to "$cs_mid" --to '@pat' --body "$work/body.tmp" >/dev/null 2>&1
once
check "flag: operator mail (rule 1's reset) leaves the finalize-refused flag up" "$fl_reason" "$(fl_cur)"
check "flag: ... and the hold stands" "$fin_rid" "$(env_val "$(cov_hold "$cs_tid" pat)" HELD_RUN)"
reply_msg '@ci-demo' "$cs_mid" 'pushed' --to '@operator' --upstream-head "feature/fl-head:$cov_head" >/dev/null
: > "$work/once.out"
once
contains "flag setup: the upstream head is recorded" "$(cat "$work/once.out")" "pm upstream-head thread=${cs_tid:0:8}"
check "flag: an upstream-head announcement leaves it up too" "$fl_reason" "$(fl_cur)"
contains "flag: the journal re-raises it under its keyword" \
    "$(tail -n 1 "$PM_STATE_DIR/needs-operator-journal/$cs_tid" 2>/dev/null)" "finalize-refused"
# Closing the thread clears the flag (a closed thread's hold is not
# flagged); reopening it, here by an upstream-head announcement, raises it
# again while the hold stands.
reply_msg '@ci-demo' "$cs_mid" 'closed' --to '@operator' --upstream-state closed >/dev/null
once
check "flag: closing the thread clears it" "no" \
    "$([[ -e "$PM_STATE_DIR/needs-operator/$cs_tid" ]] && echo yes || echo no)"
check "flag: ... the hold still stands" "$fin_rid" "$(env_val "$(cov_hold "$cs_tid" pat)" HELD_RUN)"
reply_msg '@ci-demo' "$cs_mid" 'reopened' --to '@operator' --upstream-head "feature/fl-head:$cov_base" >/dev/null
: > "$work/once.out"
once
contains "flag setup: the announcement reopens the thread" "$(cat "$work/once.out")" \
    "pm upstream-state thread=${cs_tid:0:8} state=open"
check "flag: reopening by an upstream-head announcement raises it again" "$fl_reason" "$(fl_cur)"
fl_status="$("$postmaster" status 2>/dev/null)"
contains "status: lists the finalize hold" "$fl_status" \
    "finalize holds:
  $cs_tid: agent=pat held=$fin_rid retry=- exit=1 reason=reply must name the fold"
check "status --json: lists the finalize hold" \
    '[{"agent":"pat","held_run":"'"$fin_rid"'","retry_run":null,"exit":1,"reason":"reply must name the fold"}]' \
    "$("$postmaster" status --thread "$cs_tid" --json 2>/dev/null | jq -c '.finalize_holds')"
"$postmaster" unflag "$cs_tid" >/dev/null 2>&1
check "flag: unflag clears the flag and the hold both" "no|no" \
    "$([[ -e "$PM_STATE_DIR/needs-operator/$cs_tid" ]] && echo yes || echo no)|$([[ -e "$(cov_hold "$cs_tid" pat)" ]] && echo yes || echo no)"
check "status --json: no finalize_holds key once none stands" "false" \
    "$("$postmaster" status --thread "$cs_tid" --json 2>/dev/null | jq -c 'has("finalize_holds")')"
lacks_status="$("$postmaster" status 2>/dev/null)"
not_contains "status: no finalize holds section once none stands" "$lacks_status" "finalize holds:"

# ============================================================
printf '\n== composed seats: a fetch-wait record keeps its own size and floor ==\n'
# ============================================================

# pak (k8s, gated, with a finalize script) takes `sets` again: the
# upstream-head wait and the re-freeze are k8s `sets` paths.
sed -i '/^  pat:$/,/^  pam:$/{/review-target: sets/d}' "$FORK_SANDBOX_FLEET_FILE"
sed -i 's/^  pak:$/  pak:\n    review-target: sets/' "$FORK_SANDBOX_FLEET_FILE"
k8s_origin_mirror_seed
export FORK_SANDBOX_POSTMASTER_FETCH_WINDOW=120
cs_fw_file() { printf '%s/fetch-wait/%s/%s' "$PM_STATE_DIR" "$1" "$2"; }
cs_fw_set() { sed -i "s/^$3=.*/$3=$4/" "$(cs_fw_file "$1" "$2")"; }
# A commit in the origin's source repo, not yet pushed; then pushed.
cs_fw_commit() {
    git -C "$UH_ORIGIN_SRC" -c user.email=test@example.com -c user.name=test \
        commit -q --allow-empty -m "mirror lag $1"
    git -C "$UH_ORIGIN_SRC" rev-parse HEAD
}
cs_fw_sync() { git -C "$UH_ORIGIN_SRC" push -q -f "$UH_ORIGIN_BARE" "$2:refs/heads/$1"; }
cs_fw_floor="$(git -C "$PROJECT_DIR" rev-parse HEAD)"

# Admitted into fetch-wait with the gate's xs row and a floor; a newer
# announcement To the operator supersedes the wait outside any wake, and
# the re-dispatch must still run what was admitted.
cs_new_store
printf 'revise\n' > "$work/body.tmp"
cs_mid="$("$MAIL" send --from '@carol' --to '@pak' --subject 'supersede topic' \
    --body "$work/body.tmp" --hops 8 --review-target "$rt1_branch:$rt1_sha" 2>/dev/null)"
cs_tid="$(thread_of "$cs_mid")"
once
once
# The announcement goes To the operator; carol's mail is the gated wake
# that admits pak (a non-fleet sender's wake skips the gate).
cs_fw_a="$(cs_fw_commit feature/cs-late)"
cs_fw_r="$(reply_msg '@ci-demo' "$cs_mid" 'pushed' --to '@operator' --upstream-head "feature/cs-late:$cs_fw_a")"
once
printf 'xs' > "$CS_OUT/size"
printf '%s\n' "$cs_fw_floor" > "$CS_OUT/floor"
printf '%s\n' "$cs_start" > "$CS_OUT/checkout"
reply_msg '@carol' "$cs_fw_r" 'review the push' --to '@pak' >/dev/null
: > "$STUB_ARGV_LOG"
once
check "supersede setup: pak waits on the announced head" "xs $cs_fw_floor $cs_start" \
    "$(env_val "$(cs_fw_file "$cs_tid" pak)" SIZE) $(env_val "$(cs_fw_file "$cs_tid" pak)" FLOOR) $(env_val "$(cs_fw_file "$cs_tid" pak)" CHECKOUT)"
rm -f -- "$CS_OUT/size" "$CS_OUT/floor" "$CS_OUT/checkout"
cs_fw_b="$(cs_fw_commit feature/cs-late-2)"
cs_fw_sync feature/cs-late-2 "$cs_fw_b"
reply_msg '@ci-demo' "$cs_fw_r" 'pushed again' --to '@operator' \
    --upstream-head "feature/cs-late-2:$cs_fw_b" >/dev/null
once
[[ -s "$STUB_ARGV_LOG" ]] || once
check "supersede: the re-dispatch runs the admitted xs row" "csonnet1-ropus1" "$(flag_value --pipeline)"
check "supersede: ... with the admitted floor" "$cs_fw_floor" "$(flag_value --finalize-floor)"
check "supersede: ... and the admitted start sha" "$cs_start" "$(flag_value --checkout)"
check "supersede: ... at the newest head" "upstream=$cs_fw_b" "$(flag_value --extra-ref)"

# Mirror lag: the gate's start sha is the announced head, which the pull
# mirror has not synced yet. The wake defers on the head with the sha on
# its record, and the re-dispatch starts from it once it has arrived.
cs_new_store
printf 'revise\n' > "$work/body.tmp"
cs_mid="$("$MAIL" send --from '@carol' --to '@pak' --subject 'mirror lag topic' \
    --body "$work/body.tmp" --hops 8 --review-target "$rt1_branch:$rt1_sha" 2>/dev/null)"
cs_tid="$(thread_of "$cs_mid")"
once
once
cs_lag_a="$(cs_fw_commit feature/cs-lag)"
cs_fw_r="$(reply_msg '@ci-demo' "$cs_mid" 'pushed' --to '@operator' --upstream-head "feature/cs-lag:$cs_lag_a")"
once
printf '%s\n' "$cs_lag_a" > "$CS_OUT/checkout"
reply_msg '@carol' "$cs_fw_r" 'review the push' --to '@pak' >/dev/null
: > "$STUB_ARGV_LOG"
once
rm -f -- "$CS_OUT/checkout"
check "mirror lag: the wake defers, the gate's absent sha on its record" "0|$cs_lag_a" \
    "$(cov_calls)|$(env_val "$(cs_fw_file "$cs_tid" pak)" CHECKOUT)"
cs_fw_sync feature/cs-lag "$cs_lag_a"
cs_fw_set "$cs_tid" pak NOT_BEFORE 0
: > "$work/once.out"
once
[[ -s "$STUB_ARGV_LOG" ]] || once
check "mirror lag: the re-dispatch starts from the gate's sha" "$cs_lag_a" "$(flag_value --checkout)"
contains "mirror lag: ... and the event names it" "$(pipeline_events)" "checkout=$cs_lag_a"
not_contains "mirror lag: ... refusing nothing" "$(pipeline_events)" "checkout_requested="

# The gate's sha never arrives (only the head does): the re-dispatch falls
# back to today's start, with the fallback event.
cs_new_store
printf 'revise\n' > "$work/body.tmp"
cs_mid="$("$MAIL" send --from '@carol' --to '@pak' --subject 'mirror lag fallback' \
    --body "$work/body.tmp" --hops 8 --review-target "$rt1_branch:$rt1_sha" 2>/dev/null)"
cs_tid="$(thread_of "$cs_mid")"
once
once
cs_lag_a="$(cs_fw_commit feature/cs-lag-2)"
cs_lag_b="$(git -C "$UH_ORIGIN_SRC" -c user.email=test@example.com -c user.name=test \
    commit-tree -m 'never pushed' "$(git -C "$UH_ORIGIN_SRC" mktree < /dev/null)")"
cs_fw_r="$(reply_msg '@ci-demo' "$cs_mid" 'pushed' --to '@operator' --upstream-head "feature/cs-lag-2:$cs_lag_a")"
once
printf '%s\n' "$cs_lag_b" > "$CS_OUT/checkout"
reply_msg '@carol' "$cs_fw_r" 'review the push' --to '@pak' >/dev/null
: > "$STUB_ARGV_LOG"
once
rm -f -- "$CS_OUT/checkout"
check "mirror lag (never synced): the absent sha is recorded" "$cs_lag_b" \
    "$(env_val "$(cs_fw_file "$cs_tid" pak)" CHECKOUT)"
cs_fw_sync feature/cs-lag-2 "$cs_lag_a"
cs_fw_set "$cs_tid" pak NOT_BEFORE 0
: > "$work/once.out"
once
[[ -s "$STUB_ARGV_LOG" ]] || once
check "mirror lag (never synced): the re-dispatch runs" 1 "$(cov_calls)"
check "mirror lag (never synced): ... not from the absent sha" "no" \
    "$([[ "$(flag_value --checkout)" == "$cs_lag_b" ]] && echo yes || echo no)"
contains "mirror lag (never synced): ... with the fallback event" "$(pipeline_events)" \
    "checkout=- checkout_requested=$cs_lag_b"

# A re-freeze beneath pak's own xs/floor wake queues the panel's follow
# seats; their records are written in pak's wake but are not pak's. The
# launcher wrapper snapshots fetch-wait/ at pak's spawn, before the same
# pass re-dispatches (and so removes) the followers' records.
cs_real_launcher="$FORK_SANDBOX_POSTMASTER_LAUNCHER"
cs_snap_launcher="$CS_OUT/launcher-snap.sh"
cat > "$cs_snap_launcher" <<'EOF'
#!/usr/bin/env bash
if [[ -n "${CS_FW_SNAP:-}" && ! -e "$CS_FW_SNAP" ]]; then
    mkdir -p -- "$CS_FW_SNAP"
    cp -R -- "$FORK_SANDBOX_MAIL_ROOT/.postmaster/fetch-wait/." "$CS_FW_SNAP/" 2>/dev/null
fi
exec "$CS_REAL_LAUNCHER" "$@"
EOF
chmod +x "$cs_snap_launcher"
cs_new_store
cs_fw_old="$(cs_fw_commit feature/cs-replay)"
printf 'v1\n' > "$work/body.tmp"
cs_mid="$("$MAIL" send --from '@carol' --to '@panel' --subject 'panel v1 replay' \
    --body "$work/body.tmp" --hops 8 --review-target "feature/cs-replay:$cs_fw_old" 2>/dev/null)"
cs_tid="$(thread_of "$cs_mid")"
once
for cs_s in kai kye; do
    cs_fw_set "$cs_tid" "$cs_s" SINCE "$(( $(date +%s) - 130 ))"
    cs_fw_set "$cs_tid" "$cs_s" NOT_BEFORE 0
done
once
cs_fw_new="$(git -C "$UH_ORIGIN_SRC" -c user.email=test@example.com -c user.name=test \
    commit-tree -m "unrelated replay" "$(git -C "$UH_ORIGIN_SRC" mktree < /dev/null)")"
cs_fw_sync feature/cs-replay "$cs_fw_new"
cs_fw_r="$(reply_msg '@ci-demo' "$cs_mid" 'force-pushed' --to '@operator' \
    --upstream-head "feature/cs-replay:$cs_fw_new")"
once
printf 'xs' > "$CS_OUT/size"
printf '%s\n' "$cs_fw_floor" > "$CS_OUT/floor"
cs_snap="$CS_OUT/fw-snap"
rm -rf -- "$cs_snap"
: > "$STUB_ARGV_LOG"
reply_msg '@carol' "$cs_fw_r" 'review the new head' --to '@pak' >/dev/null
FORK_SANDBOX_POSTMASTER_LAUNCHER="$cs_snap_launcher" CS_FW_SNAP="$cs_snap" \
    CS_REAL_LAUNCHER="$cs_real_launcher" once
contains "followers setup: the re-freeze queued the panel" "$(cat "$work/once.out")" \
    "pm review-target-refrozen-wake thread=${cs_tid:0:8} agents=kai,kye"
contains "followers setup: beneath pak's own xs wake" "$(pipeline_events)" \
    "agent=pak size=xs requested=xs spec=csonnet1-ropus1 floor=$cs_fw_floor"
for cs_s in kai kye; do
    check "followers: $cs_s's record is byte-identical to a plain seat's" \
        "$(printf 'TRIGGER=%s\nRETRY=0\nKIND=review-target\nKEY=\nSINCE=0\nATTEMPTS=0\nNOT_BEFORE=0\n' "$cs_mid")" \
        "$(cat "$cs_snap/$cs_tid/$cs_s" 2>/dev/null)"
done
unset FORK_SANDBOX_POSTMASTER_FETCH_WINDOW

finish_suite
