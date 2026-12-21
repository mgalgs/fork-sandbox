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
# message already routed: the shape of a long-lived store between bursts.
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
PY
}

pc_have_pidns=0
if unshare -rpf --mount-proc true 2>/dev/null; then
    pc_have_pidns=1
fi

# Prints how many processes "$@" started, counted in a fresh pid namespace.
pc_forks() {
    # shellcheck disable=SC2016  # expanded by the inner bash
    unshare -rpf --mount-proc bash -c '
        read -r _ _ _ _ a < /proc/loadavg
        "$@" > /dev/null 2>&1
        read -r _ _ _ _ b < /proc/loadavg
        printf "%s" "$(( b - a ))"' _ "$@"
}

# The route pass alone, sourced (see the script's own tail), so the count
# is the route pass's and nothing else's.
pc_route_pass_only() {
    # shellcheck disable=SC2016  # expanded by the inner bash
    pc_forks bash -c 'source "$1"; pm_route_pass "$2"' _ "$postmaster" "$PROJECT_DIR"
}

PC_THREADS=1000
PC_PER=20
# A cost that does not grow with the store differs between a 10-message and
# a 20,000-message store by at most a few processes (a glob that matches
# nothing vs something); per-item spawning differs by tens of thousands.
PC_SLACK=25

new_scratch_root PC_SMALL
pc_make_store "$PC_SMALL" 5 2
new_scratch_root PC_LARGE
pc_make_store "$PC_LARGE" "$PC_THREADS" "$PC_PER"

# ============================================================
printf '\n== route pass: an already-routed message costs no process ==\n'
# ============================================================

if (( pc_have_pidns )); then
    small="$(FORK_SANDBOX_MAIL_ROOT="$PC_SMALL" pc_route_pass_only)"
    large="$(FORK_SANDBOX_MAIL_ROOT="$PC_LARGE" pc_route_pass_only)"
    printf '        route pass: %s processes on 10 messages, %s on %s\n' \
        "$small" "$large" "$(( PC_THREADS * PC_PER ))"
    if (( large - small <= PC_SLACK )); then
        ok "route pass over $(( PC_THREADS * PC_PER )) routed messages spawns no more than over 10"
    else
        no "route pass over $(( PC_THREADS * PC_PER )) routed messages spawns no more than over 10" \
            "small store $small, large store $large"
    fi
else
    ok "SKIP route pass cost: no unprivileged pid namespace here"
fi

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
old_tid="aaaa0007-0000-4000-8000-000000000007"
old_mid="bbbb0007-0003-4000-8000-000000000003"
rm -f -- "$PC_LARGE/.postmaster/routed/$old_mid"
once
check "marker removed between passes: the message routes again" 1 \
    "$(grep -c -- "^sbx-mail-${old_tid:0:8}-alice-" "$STUB_ARGV_LOG")"
check "marker removed between passes: marker written back" yes \
    "$([[ -e "$PC_LARGE/.postmaster/routed/$old_mid" ]] && echo yes || echo no)"

# ============================================================
printf '\n== pass event: one per pass, every stage, seconds ==\n'
# ============================================================

pc_pass_re='^pm pass index=[0-9]+\.[0-9]{3} hook-reap=[0-9]+\.[0-9]{3} route=[0-9]+\.[0-9]{3} held=[0-9]+\.[0-9]{3} finalize-held=[0-9]+\.[0-9]{3} fetch-wait=[0-9]+\.[0-9]{3} retry=[0-9]+\.[0-9]{3} harvest=[0-9]+\.[0-9]{3} regate-timer=[0-9]+\.[0-9]{3} k8s-dead-reap=[0-9]+\.[0-9]{3} k8s-retention=[0-9]+\.[0-9]{3} deferral=[0-9]+\.[0-9]{3} hook=[0-9]+\.[0-9]{3} total=[0-9]+\.[0-9]{3}$'
check "deliver --once: exactly one pass event" 1 "$(grep -c '^pm pass ' "$work/once.out")"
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

old_mid2="bbbb0009-0004-4000-8000-000000000004"
old_tid2="aaaa0009-0000-4000-8000-000000000009"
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

printf '\n%s passed, %s failed\n' "$pass" "$fail"
(( fail == 0 ))
