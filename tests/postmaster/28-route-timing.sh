#!/usr/bin/env bash
# shellcheck extended-analysis=false  # see shellcheck-memory-budget-test.sh
# tests/postmaster/28-route-timing.sh — fork-sandbox-postmaster.sh: the
# `route-msg` event, which says where one message's route time went.
#
# Usage: tests/postmaster/28-route-timing.sh  (or all files at once:
# tests/fork-sandbox-postmaster-test.sh)
#
# The fixture has the shape that made route slow in production: a thread
# of a few hundred messages, all routed, with a few hundred harvested runs
# in its run index, and new mail on it that one seat's wake-when gate
# defers and another seat spawns on. Set RT_SHOW=1 to print every
# route-msg line the file sees (how a step's cost is read off the fixture).

set -uo pipefail

# shellcheck source-path=SCRIPTDIR source=lib.sh
source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/lib.sh"

# tess is gated by wake-when: gate, which defers (exit 1).
printf 'Route timing fixture seat.\n' > "$FORK_SANDBOX_PERSONAS_DIR/tess.md"
sed -i 's/^agents:$/agents:\n  tess:\n    wake-when: gate/' "$FORK_SANDBOX_FLEET_FILE"
new_root RT_HOOKS
export FORK_SANDBOX_HOOKS_DIR="$RT_HOOKS"
printf '#!/usr/bin/env bash\nexit 1\n' > "$RT_HOOKS/wake-when.gate"
chmod +x "$RT_HOOKS/wake-when.gate"

RT_MSGS="${RT_MSGS:-300}"
RT_RUNS="${RT_RUNS:-300}"

# Adds $3 old messages (copies of message file $2's headers under fresh ids,
# routed) and $4 harvested runs of carol/tess/alice to thread $1.
rt_grow_thread() {
    python3 - "$FORK_SANDBOX_MAIL_ROOT" "$@" <<'PY'
import os, sys
root, tid, src, nmsg, nruns = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4]), int(sys.argv[5])
head = open(src).read().split("\n\n", 1)[0].split("\n")
d = os.path.join(root, "threads", tid)
pm = os.path.join(root, ".postmaster")
for sub in ("routed", "runs", "harvested", "seq"):
    os.makedirs(os.path.join(pm, sub), exist_ok=True)
for m in range(nmsg):
    mid = "cccc%04x-0000-4000-8000-%012x" % (m, m)
    lines = []
    for l in head:
        if l.startswith("Message-ID:"):
            l = "Message-ID: " + mid
        elif l.startswith("From:"):
            l = "From: " + ("@carol" if m % 2 else "@alice")
        lines.append(l)
    with open(os.path.join(d, "%03d-%s.msg" % (m + 2, mid)), "w") as f:
        f.write("\n".join(lines) + "\n\nold reply %d\n" % m)
    open(os.path.join(pm, "routed", mid), "w").close()
agents = ("carol", "tess", "alice")
with open(os.path.join(pm, "seq", tid), "a") as seq:
    for r in range(nruns):
        rid = "dddd%04x-0000-4000-8000-%012x" % (r, r)
        with open(os.path.join(pm, "runs", rid + ".env"), "w") as f:
            f.write("AGENT=%s\nTHREAD=%s\nTRIGGER=%s\nRUN_DIR=/nonexistent/%s\n"
                    "HARNESS=claude\nBACKEND=local\nVIA=to\n" % (agents[r % 3], tid, tid, rid))
        open(os.path.join(pm, "harvested", rid), "w").close()
        seq.write(rid + "\n")
PY
}

# A fresh store holding the big thread; sets rt_tid and rt_root.
rt_store() {
    new_scratch_root FORK_SANDBOX_MAIL_ROOT
    export FORK_SANDBOX_MAIL_ROOT
    PM_STATE_DIR="$FORK_SANDBOX_MAIL_ROOT/.postmaster"
    : > "$STUB_ARGV_LOG"
    rt_root="$(send_msg '@operator' '@alice' 'timing topic' 'kickoff' 8)"
    rt_tid="$(thread_of "$rt_root")"
    mkdir -p "$PM_STATE_DIR/routed"
    : > "$PM_STATE_DIR/routed/$rt_root"
    rt_grow_thread "$rt_tid" "$(msg_file_of "$rt_root")" "$RT_MSGS" "$RT_RUNS"
}

# The route-msg line for message $1 in the last pass's output.
rt_line() { grep "^pm route-msg .* msg=${1:0:8} " "$work/once.out" || true; }
rt_field() { tr ' ' '\n' <<< "$1" | sed -n "s/^$2=//p"; }
rt_show() { [[ -z "${RT_SHOW:-}" ]] || grep '^pm route-msg ' "$work/once.out" | sed 's/^/        /'; }

# Checks line $2 ($1 names it): secs, outcome $3, seats $4, steps $5...
# present, and the named steps (other excluded) within 10% of secs.
rt_check_line() {
    local label="$1" line="$2" outcome="$3" seats="$4"
    shift 4
    if [[ -z "$line" ]]; then
        no "$label: one route-msg line" "none in: $(grep '^pm route-msg' "$work/once.out")"
        return
    fi
    check "$label: one route-msg line" 1 "$(grep -c . <<< "$line")"
    check "$label: thread field" "${rt_tid:0:8}" "$(rt_field "$line" thread)"
    check "$label: outcome" "$outcome" "$(rt_field "$line" outcome)"
    check "$label: seats" "$seats" "$(rt_field "$line" seats)"
    local key
    for key in secs other "$@"; do
        if [[ "$(rt_field "$line" "$key")" =~ ^[0-9]+\.[0-9]{3}$ ]]; then
            ok "$label: $key=S.mmm"
        else
            no "$label: $key=S.mmm" "$line"
        fi
    done
    local verdict
    verdict="$(python3 - "$line" <<'PY'
import sys
f = dict(w.split("=", 1) for w in sys.argv[1].split()[2:])
fixed = {"thread", "msg", "secs", "outcome", "seats", "other"}
steps = sum(float(v) for k, v in f.items() if k not in fixed)
secs = float(f["secs"])
print("ok" if secs > 0 and abs(secs - steps) <= 0.1 * secs else "steps=%.3f secs=%.3f" % (steps, secs))
PY
)"
    check "$label: the steps sum to within 10% of secs" ok "$verdict"
}

export FORK_SANDBOX_POSTMASTER_ROUTE_TIMING_MIN=0

# ============================================================
printf '\n== route-msg: a deferred message and a spawning message ==\n'
# ============================================================

rt_store
rt_defer="$(reply_msg '@alice' "$rt_root" 'for tess' --to '@tess')"
rt_spawn="$(reply_msg '@alice' "$rt_root" 'for carol' --to '@carol')"
# The production default debounce, with the whole thread long quiet, so its
# per-message mtime walk is timed too.
touch -d '-1 hour' "$FORK_SANDBOX_MAIL_ROOT/threads/$rt_tid"/*.msg
FORK_SANDBOX_POSTMASTER_DEBOUNCE=30 once
rt_show
rt_check_line "deferred" "$(rt_line "$rt_defer")" deferred 1 \
    headers debounce sender expand budget plan resolve gate-context gate-hook gate-verdict live-check
rt_check_line "spawned" "$(rt_line "$rt_spawn")" spawned 1 \
    headers debounce sender expand budget plan resolve admission snapshot handoff launch-prep launch record live-check
not_contains "deferred: no launch step" "$(rt_line "$rt_defer")" " launch="
check "routing unchanged: carol spawned once" 1 "$(grep -c -- '^----CALL----' "$STUB_ARGV_LOG")"
contains "routing unchanged: tess's wake is deferred" "$(cat "$PM_STATE_DIR/wake-deferred/$rt_tid" 2>/dev/null)" "tess $rt_defer"
contains "routing unchanged: the defer event" "$(cat "$work/once.out")" "pm defer thread=${rt_tid:0:8} agent=tess reason=wake-when"
check "one route-msg line per handled message" 2 "$(grep -c '^pm route-msg ' "$work/once.out")"

# ============================================================
printf '\n== route-msg: two seats on one message ==\n'
# ============================================================

# From carol (who has a live run since the pass above): tess defers, alice
# spawns, and each step is one field summed over both seats.
rt_both="$(reply_msg '@carol' "$rt_root" 'for both' --to '@tess, @alice')"
once
rt_show
rt_check_line "two seats" "$(rt_line "$rt_both")" "deferred,spawned" 2 resolve gate-hook launch
check "two seats: resolve is one field" 1 "$(grep -o ' resolve=' <<< "$(rt_line "$rt_both")" | wc -l)"

# ============================================================
printf '\n== route-msg: the fast path and the threshold ==\n'
# ============================================================

once
check "fast path: a pass over routed mail emits no route-msg" 0 "$(grep -c '^pm route-msg ' "$work/once.out")"
contains "fast path: the pass line is still there" "$(cat "$work/once.out")" "pm pass "

rt_store
rt_quiet="$(reply_msg '@alice' "$rt_root" 'for carol' --to '@carol')"
FORK_SANDBOX_POSTMASTER_ROUTE_TIMING_MIN=600 once
check "threshold: a message under it emits nothing" 0 "$(grep -c '^pm route-msg ' "$work/once.out")"
check "threshold: the message still spawned" 1 "$(grep -c -- '^----CALL----' "$STUB_ARGV_LOG")"
if [[ -e "$PM_STATE_DIR/routed/$rt_quiet" ]]; then
    ok "threshold: the message is routed"
else
    no "threshold: the message is routed"
fi

rt_store
reply_msg '@alice' "$rt_root" 'for carol' --to '@carol' > /dev/null
FORK_SANDBOX_POSTMASTER_ROUTE_TIMING_MIN=0.0001 once
check "threshold: decimals are read" 1 "$(grep -c '^pm route-msg ' "$work/once.out")"

rt_store
reply_msg '@alice' "$rt_root" 'for carol' --to '@carol' > /dev/null
FORK_SANDBOX_POSTMASTER_ROUTE_TIMING_MIN=bogus once
rt_bogus="$(grep '^pm route-msg ' "$work/once.out" || true)"
if [[ -z "$rt_bogus" ]]; then
    ok "threshold: an unusable value is the 1 s default (nothing at under 1 s)"
else
    rt_secs="$(rt_field "$rt_bogus" secs)"
    if (( ${rt_secs%%.*} >= 1 )); then
        ok "threshold: an unusable value is the 1 s default"
    else
        no "threshold: an unusable value is the 1 s default" "$rt_bogus"
    fi
fi

# ============================================================
printf '\n== route-msg: the timing itself starts no process ==\n'
# ============================================================

# Below the threshold nothing is emitted and nothing forks; at it, each
# line is one pm_event, whose own SIGPIPE-guard subshell every event line
# pays.
rt_count_forks() {
    # shellcheck disable=SC2016  # expanded by the inner bash
    FORK_SANDBOX_POSTMASTER_ROUTE_TIMING_MIN="$1" unshare -rpf --mount-proc bash -c '
        source "$1"
        PM_EVENTS_ENABLED=1
        read -r _ _ _ _ a < /proc/loadavg
        for i in 1 2 3 4 5 6 7 8 9 10; do
            pm_rt_begin aaaa0000-tid bbbb0000-mid
            pm_rt_lap headers; pm_rt_seat; pm_rt_lap resolve
            pm_rt_event_outcome "spawn thread=aaaa0000 agent=x run=y via=to"
            pm_rt_outcome pended
            pm_rt_lap resolve
            pm_rt_end > /dev/null
        done
        read -r _ _ _ _ b < /proc/loadavg
        echo $(( b - a ))' _ "$postmaster"
}
if unshare -rpf --mount-proc true 2>/dev/null; then
    check "no fork: ten timed messages under the threshold start no process" 0 "$(rt_count_forks 600)"
    check "no fork: ten emitted lines cost only pm_event's own subshell each" 10 "$(rt_count_forks 0)"
else
    ok "SKIP no-fork check: no unprivileged pid namespace here"
fi

# shellcheck disable=SC2016  # expanded by the inner bash
rt_unit="$(bash -c '
    source "$1"
    PM_EVENTS_ENABLED=1
    pm_rt_begin aaaa0000-tid bbbb0000-mid
    pm_rt_lap headers; pm_rt_seat; pm_rt_lap resolve; pm_rt_seat; pm_rt_lap resolve
    pm_event "defer thread=aaaa0000 agent=x reason=wake-when" > /dev/null
    pm_event "refuse thread=aaaa0000 agent=y reason=no-grant" > /dev/null
    pm_event "defer thread=aaaa0000 agent=z reason=wake-when" > /dev/null
    FORK_SANDBOX_POSTMASTER_ROUTE_TIMING_MIN=0 pm_rt_end' _ "$postmaster")"
contains "unit: outcomes are distinct, in order, a grant refuse is held" "$rt_unit" " outcome=deferred,held seats=2 headers="
check "unit: a step that comes round again is one field" 1 "$(grep -o ' resolve=' <<< "$rt_unit" | wc -l)"
contains "unit: the line ends with other=" "$rt_unit" " other="

printf '\n%s passed, %s failed\n' "$pass" "$fail"
(( fail == 0 ))
