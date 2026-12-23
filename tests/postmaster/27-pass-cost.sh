#!/usr/bin/env bash
# shellcheck extended-analysis=false  # see shellcheck-memory-budget-test.sh
# tests/postmaster/27-pass-cost.sh — fork-sandbox-postmaster.sh: what a
# deliver pass costs on a large store with no new mail, and that new mail on
# that store still routes exactly as on a small one.
#
# Usage: tests/postmaster/27-pass-cost.sh  (or all files at once:
# tests/fork-sandbox-postmaster-test.sh)
#
# Cost is counted in processes: the command runs as pid 1's child in a
# fresh pid namespace (`unshare -rpf --mount-proc`), where the last pid
# /proc/loadavg reports is exactly how many processes it has started. A
# stage that spends a process per stored message or thread makes the large
# store's count tens of thousands higher than the small one's; the checks
# below allow a small constant difference, never one that grows with the
# store. Where unprivileged pid namespaces are unavailable the cost checks
# are skipped (and say so); the routing checks still run.

set -uo pipefail

# shellcheck source-path=SCRIPTDIR source=lib.sh
source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/lib.sh"

# Writes a store of $2 threads of $3 messages each under mail root $1, every
# message already routed, every odd thread with a review target, every third
# with a spent retry record, every fifth with a spent wake deferral, every
# fourth with an empty held-seat dir, every seventh with a standing
# finalize hold, every ninth with a standing grant hold, every tenth with a
# recently harvested k8s run: the shape of a long-lived store between
# bursts. Records the postmaster writes itself (retry, held) take the shape
# its writers (pm_retry_raw_write, pm_held_write) give them.
# Written directly (python, not `mail send`) because tens of thousands of
# sends would take minutes; the files have the shape the mail writer gives
# them ("<NNN>-<Message-ID>.msg", a header block, a blank line, a body).
pc_make_store() {
    python3 - "$@" <<'PY'
import os, sys
root, nt, per = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
routed = os.path.join(root, ".postmaster", "routed")
os.makedirs(routed, exist_ok=True)
for t in range(nt):
    tid = "aaaa%04x-0000-4000-8000-%012x" % (t, t)
    d = os.path.join(root, "threads", tid)
    os.makedirs(d, exist_ok=True)
    for m in range(1, per + 1):
        mid = tid if m == 1 else "bbbb%04x-%04x-4000-8000-%012x" % (t, m, m)
        with open(os.path.join(d, "%03d-%s.msg" % (m, mid)), "w") as f:
            f.write("Message-ID: %s\nThread-ID: %s\nFrom: @operator-x\n"
                    "To: @alice\nSubject: old\nX-Hops: 8\n\nold body\n" % (mid, tid))
        open(os.path.join(routed, mid), "w").close()
    if t % 2:
        rt = os.path.join(root, ".postmaster", "review-target")
        os.makedirs(rt, exist_ok=True)
        with open(os.path.join(rt, tid + ".env"), "w") as f:
            f.write("BRANCH=pc-branch-%d\nSHA=%040x\nVERSION=1\nSET_BY=@alice\nSET_AT=0\n" % (t, t))
    if t % 3 == 1:
        # A retry record that is history only: its retries are spent.
        rd = os.path.join(root, ".postmaster", "retries", tid)
        os.makedirs(rd, exist_ok=True)
        with open(os.path.join(rd, "dana"), "w") as f:
            f.write("FAILS=3\nSTATE=exhausted\nREASON=failed\nTRIGGER=%s\n"
                    "ATTEMPT=3\nMAX=3\nLAST_FAILED_RUN=pc-run-%d\n" % (tid, t))
    if t % 5 == 2:
        # A wake deferral whose timed re-gates are spent (4, the default),
        # long since flagged: it stands until a wake clears it.
        pm = os.path.join(root, ".postmaster")
        for sub in ("wake-deferred", "deferral-marks"):
            os.makedirs(os.path.join(pm, sub), exist_ok=True)
        with open(os.path.join(pm, "wake-deferred", tid), "w") as f:
            f.write("carol %s 0 4\n" % tid)
        with open(os.path.join(pm, "deferral-marks", tid), "w") as f:
            f.write("%d\n" % per)
    if t % 4 == 3:
        # The dir a released held seat leaves behind.
        os.makedirs(os.path.join(root, ".postmaster", "held", tid), exist_ok=True)
    if t % 7 == 5:
        # A held composed wake whose cover-only retry already ran: it stands
        # until the operator acts.
        fd = os.path.join(root, ".postmaster", "finalize-held", tid)
        os.makedirs(fd, exist_ok=True)
        with open(os.path.join(fd, "erin"), "w") as f:
            f.write("HELD_RUN=pc-held-%d\nTRIGGER=%s\nSINCE=0\nEXIT=2\n"
                    "RETRY_RUN=pc-cover-%d\nPENDING=\nREASON=\n" % (t, tid, t))
    if t % 9 == 4:
        # A k8s seat held for a grant that has not come (karl: grant:
        # required; not quiet): it stands, and its thread stays busy.
        hd = os.path.join(root, ".postmaster", "held", tid)
        os.makedirs(hd, exist_ok=True)
        with open(os.path.join(hd, "karl"), "w") as f:
            f.write("TRIGGER=%s\nSINCE=0\nRETRY=\nQUIET=0\n" % tid)
    if t % 10 == 3:
        # A k8s run harvested just now: well inside the retention window.
        pm = os.path.join(root, ".postmaster")
        for sub in ("runs", "harvested"):
            os.makedirs(os.path.join(pm, sub), exist_ok=True)
        rid = "pc-k8s-run-%d" % t
        with open(os.path.join(pm, "runs", rid + ".env"), "w") as f:
            f.write("AGENT=karen\nTHREAD=%s\nBACKEND=k8s\n"
                    "BRANCH=sbx-mail-%s-karen-1\nRUN_DIR=/nonexistent/%s\n"
                    % (tid, tid[:8], rid))
        open(os.path.join(pm, "harvested", rid), "w").close()
PY
}

pc_have_pidns=0
if unshare -rpf --mount-proc true 2>/dev/null; then
    pc_have_pidns=1
fi

# Prints how many processes "$@" started, counted in a fresh pid namespace,
# and returns "$@"'s own status: a count of a command that failed (a stage
# that does not exist, a deliver refused at startup) measures nothing.
pc_forks() {
    # shellcheck disable=SC2016  # expanded by the inner bash
    unshare -rpf --mount-proc bash -c '
        read -r _ _ _ _ a < /proc/loadavg
        rc=0
        "$@" > /dev/null 2>&1 || rc=$?
        read -r _ _ _ _ b < /proc/loadavg
        printf "%s" "$(( b - a ))"
        exit "$rc"' _ "$@"
}

# Prints how many processes stage function "$2..." spent on mail root $1,
# sourced (see the script's own tail) so the count is that stage's alone.
pc_stage_forks() {
    local root="$1"
    shift
    # shellcheck disable=SC2016  # expanded by the inner bash
    FORK_SANDBOX_MAIL_ROOT="$root" pc_forks bash -c 'source "$1"; shift; "$@"' _ "$postmaster" "$@"
}

# Checks that stage "$2..." spends no more on the large store than on the
# small one, beyond PC_SLACK; $1 names it.
pc_check_stage() {
    local label="$1" small large
    shift
    if (( ! pc_have_pidns )); then
        ok "SKIP $label cost: no unprivileged pid namespace here"
        return 0
    fi
    local small_rc=0 large_rc=0
    small="$(pc_stage_forks "$PC_SMALL" "$@")" || small_rc=$?
    large="$(pc_stage_forks "$PC_LARGE" "$@")" || large_rc=$?
    printf '        %s: %s processes on the small store, %s on the large\n' "$label" "$small" "$large"
    if (( small_rc || large_rc )) || [[ ! "$small" =~ ^[0-9]+$ || ! "$large" =~ ^[0-9]+$ ]]; then
        no "$label: costs no more on the large store than on the small one" \
            "not measured: exit $small_rc on the small store, $large_rc on the large; counts '$small' '$large'"
    elif (( large - small <= PC_SLACK )); then
        ok "$label: costs no more on the large store than on the small one"
    else
        no "$label: costs no more on the large store than on the small one" \
            "small store $small, large store $large"
    fi
}

PC_THREADS=1000
PC_PER=20
# A cost that does not grow with the store differs between the small store
# and the large one by at most a few processes (a glob that matches nothing
# vs something); per-item spawning differs by thousands.
PC_SLACK=25

new_scratch_root PC_SMALL
pc_make_store "$PC_SMALL" 5 2
new_scratch_root PC_LARGE
pc_make_store "$PC_LARGE" "$PC_THREADS" "$PC_PER"

# ============================================================
printf '\n== route pass: an already-routed message costs no process ==\n'
# ============================================================

pc_check_stage "route pass over $(( PC_THREADS * PC_PER )) routed messages" \
    pm_route_pass "$PROJECT_DIR"

# ============================================================
printf '\n== every other stage: nothing to do costs nothing per item ==\n'
# ============================================================
# Two whole passes first, so every per-pass record (hook marks, the run
# index) is in its steady state: what is measured is a pass that finds
# nothing new.

for pc_root in "$PC_SMALL" "$PC_LARGE"; do
    FORK_SANDBOX_MAIL_ROOT="$pc_root" once
    FORK_SANDBOX_MAIL_ROOT="$pc_root" once
done
pc_check_stage "hook pass over $PC_THREADS threads, half with a review target" \
    pm_hook_pass "$PROJECT_DIR"
pc_check_stage "retry pass over $(( PC_THREADS / 3 )) spent retry records" \
    pm_retry_pass "$PROJECT_DIR"
pc_check_stage "regate-timer pass over $(( PC_THREADS / 5 )) spent wake deferrals" \
    pm_regate_timer_pass "$PROJECT_DIR"
pc_check_stage "deferral pass over $(( PC_THREADS / 5 )) flagged wake deferrals" \
    pm_deferral_pass
pc_check_stage "held pass over $(( PC_THREADS / 4 )) released threads and $(( PC_THREADS / 9 )) standing grant holds" \
    pm_held_pass "$PROJECT_DIR"
pc_check_stage "finalize-held pass over $(( PC_THREADS / 7 )) standing holds" \
    pm_finalize_held_pass "$PROJECT_DIR"
# A due retention sweep (its throttle stamp cleared), every k8s run inside
# the window: nothing to probe or reap.
rm -f -- "$PC_SMALL/.postmaster/k8s-retention-last" "$PC_LARGE/.postmaster/k8s-retention-last"
pc_check_stage "due k8s-retention sweep over $(( PC_THREADS / 10 )) recent k8s runs" \
    pm_k8s_retention_pass
# The measurement itself: a stage that cannot run counts as unmeasured,
# never as cheap.
if (( pc_have_pidns )); then
    if pc_stage_forks "$PC_SMALL" pm_no_such_stage >/dev/null; then
        no "cost measurement: a command that fails is reported as failed" "it returned 0"
    else
        ok "cost measurement: a command that fails is reported as failed"
    fi
fi
# And the whole of it: one `deliver --once` (lock, startup checks, every
# stage, the pass event), as the deliver loop runs it every interval.
pc_check_stage "whole deliver --once pass with no new mail" \
    "$postmaster" deliver --project "$PROJECT_DIR" --once
FORK_SANDBOX_MAIL_ROOT="$PC_LARGE" once
printf '        large store, no new mail: %s\n' "$(grep '^pm pass ' "$work/once.out")"

# ============================================================
printf '\n== large store: new mail routes as on a small one ==\n'
# ============================================================

export FORK_SANDBOX_MAIL_ROOT="$PC_LARGE"
: > "$STUB_ARGV_LOG"
mid="$(send_msg '@alice' '@bob' 'pc new thread' 'new mail on a big store')"
tid="$(thread_of "$mid")"
short="${tid:0:8}"
once
check "new thread on a large store: bob is woken once" 1 \
    "$(grep -c -- "^sbx-mail-$short-bob-" "$STUB_ARGV_LOG")"
contains "new thread on a large store: spawn event" "$(cat "$work/once.out")" \
    "pm spawn thread=$short agent=bob"
check "new thread on a large store: routed marker written" yes \
    "$([[ -e "$PC_LARGE/.postmaster/routed/$mid" ]] && echo yes || echo no)"
check "new thread on a large store: no old message re-routes" 1 \
    "$(grep -c -- '^----CALL----' "$STUB_ARGV_LOG")"

# A marker made by another path between passes is honoured: the message
# counts as routed and wakes no one.
: > "$STUB_ARGV_LOG"
mid2="$(reply_msg '@alice' "$mid" 'second message, pre-marked')"
: > "$PC_LARGE/.postmaster/routed/$mid2"
once
check "marker created between passes: the message wakes no one" 0 \
    "$(grep -c -- '^----CALL----' "$STUB_ARGV_LOG")"

# A marker removed by hand between passes is honoured too: an old message
# routes again, exactly as a new one would (operator mail from a sender the
# fleet does not know, addressed to alice).
: > "$STUB_ARGV_LOG"
old_tid="aaaa0006-0000-4000-8000-000000000006"
old_mid="bbbb0006-0003-4000-8000-000000000003"
rm -f -- "$PC_LARGE/.postmaster/routed/$old_mid"
once
check "marker removed between passes: the message routes again" 1 \
    "$(grep -c -- "^sbx-mail-${old_tid:0:8}-alice-" "$STUB_ARGV_LOG")"
check "marker removed between passes: marker written back" yes \
    "$([[ -e "$PC_LARGE/.postmaster/routed/$old_mid" ]] && echo yes || echo no)"

# ============================================================
printf '\n== pass event: one per pass, every stage, seconds ==\n'
# ============================================================

# The first pass of a long-lived loop adds harvest-first ahead of route;
# --once never does.
pc_hf=' harvest-first=[0-9]+\.[0-9]{3}'
pc_pass_re='^pm pass index=[0-9]+\.[0-9]{3} hook-reap=[0-9]+\.[0-9]{3}('"$pc_hf"')? route=[0-9]+\.[0-9]{3} held=[0-9]+\.[0-9]{3} finalize-held=[0-9]+\.[0-9]{3} fetch-wait=[0-9]+\.[0-9]{3} retry=[0-9]+\.[0-9]{3} harvest=[0-9]+\.[0-9]{3} regate-timer=[0-9]+\.[0-9]{3} k8s-dead-reap=[0-9]+\.[0-9]{3} k8s-retention=[0-9]+\.[0-9]{3} deferral=[0-9]+\.[0-9]{3} hook=[0-9]+\.[0-9]{3} total=[0-9]+\.[0-9]{3}$'
check "deliver --once: exactly one pass event" 1 "$(grep -c '^pm pass ' "$work/once.out")"
check "deliver --once: no harvest-first stage" 0 "$(grep -c 'harvest-first=' "$work/once.out")"
check "deliver --once: the pass event names every stage, in order, then the total" 1 \
    "$(grep -cE "$pc_pass_re" "$work/once.out")"
check "deliver --once: the pass event is the last line" pass \
    "$(tail -n1 "$work/once.out" | cut -d' ' -f2)"
# The total covers the stages: it is at least the route pass on this store.
read -r pc_route pc_total < <(sed -nE 's/^pm pass .* route=([0-9.]+) .* total=([0-9.]+)$/\1 \2/p' "$work/once.out")
check "deliver --once: total is no less than the route stage" yes \
    "$( (( 10#${pc_total//./} >= 10#${pc_route//./} )) && echo yes || echo no)"

# Bash 4 has no $EPOCHREALTIME: deliver must still run under set -u, with
# the stage times in whole seconds. Sourced with the variable unset, which
# is exactly how a bash 4 shell sees it.
pc_b4_out="$(FORK_SANDBOX_MAIL_ROOT="$PC_SMALL" bash -c '
    source "$1"
    unset EPOCHREALTIME
    cmd_deliver --project "$2" --once' _ "$postmaster" "$PROJECT_DIR" 2>&1)"
pc_b4_rc=$?
check "no \$EPOCHREALTIME (bash 4): deliver --once succeeds" 0 "$pc_b4_rc"
check "no \$EPOCHREALTIME (bash 4): the pass event names every stage, in whole seconds" 1 \
    "$(grep -E "$pc_pass_re" <<< "$pc_b4_out" | grep -cvE '=[0-9]+\.[0-9]*[1-9]')"

# ============================================================
printf '\n== large store, one long-lived deliver loop: mail between passes ==\n'
# ============================================================
# The same process across passes, so anything the loop kept from one pass
# to the next would show here: a message arriving between two passes wakes
# its seat, and a marker removed by hand between two passes re-routes.

: > "$STUB_ARGV_LOG"
pc_log="$work/pc-loop.log"
FORK_SANDBOX_POSTMASTER_INTERVAL=1 \
    "$postmaster" deliver --project "$PROJECT_DIR" > "$pc_log" 2>&1 &
pc_pid=$!

pc_wait_spawns() {
    local want="$1" i
    for (( i = 0; i < 600; i++ )); do
        (( $(grep -c -- '^----CALL----' "$STUB_ARGV_LOG") >= want )) && return 0
        sleep 0.1
    done
    return 1
}

pc_wait_passes() {
    local want="$1" i
    for (( i = 0; i < 600; i++ )); do
        (( $(grep -c '^pm pass ' "$pc_log") >= want )) && return 0
        sleep 0.1
    done
    return 1
}
pc_wait_passes 1 || no "long-lived loop: a first pass finishes" "$(cat "$pc_log")"
mid3="$(send_msg '@alice' '@carol' 'pc loop' 'arrives between passes')"
tid3="$(thread_of "$mid3")"
if pc_wait_spawns 1; then
    ok "long-lived loop: a message arriving between passes wakes its seat"
else
    no "long-lived loop: a message arriving between passes wakes its seat" "$(cat "$pc_log")"
fi
check "long-lived loop: the woken seat is carol" 1 \
    "$(grep -c -- "^sbx-mail-${tid3:0:8}-carol-" "$STUB_ARGV_LOG")"

old_mid2="bbbb0008-0004-4000-8000-000000000004"
old_tid2="aaaa0008-0000-4000-8000-000000000008"
rm -f -- "$PC_LARGE/.postmaster/routed/$old_mid2"
if pc_wait_spawns 2; then
    ok "long-lived loop: a marker removed between passes re-routes its message"
else
    no "long-lived loop: a marker removed between passes re-routes its message" "$(cat "$pc_log")"
fi
check "long-lived loop: the re-routed message wakes alice" 1 \
    "$(grep -c -- "^sbx-mail-${old_tid2:0:8}-alice-" "$STUB_ARGV_LOG")"

pc_passes="$(grep -c '^pm pass ' "$pc_log")"
pc_wait_passes $(( pc_passes + 1 )) || no "long-lived loop: another pass finishes" "$(cat "$pc_log")"
kill "$pc_pid" 2>/dev/null || true
wait "$pc_pid" 2>/dev/null || true
check "long-lived loop: every pass event names every stage" "$(grep -c '^pm pass ' "$pc_log")" \
    "$(grep -cE "$pc_pass_re" "$pc_log")"
check "long-lived loop: the first pass event names harvest-first, ahead of route" 1 \
    "$(grep -m1 '^pm pass ' "$pc_log" | grep -cE "^pm pass index=[^ ]+ hook-reap=[^ ]+$pc_hf route=")"
check "long-lived loop: no later pass event names harvest-first" 0 \
    "$(grep '^pm pass ' "$pc_log" | tail -n +2 | grep -c 'harvest-first=')"

printf '\n%s passed, %s failed\n' "$pass" "$fail"
(( fail == 0 ))
