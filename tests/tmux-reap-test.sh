#!/usr/bin/env bash
# tmux-reap-test.sh — Exercise tmux-reap.sh against a PRIVATE tmux server.
#
# Usage: tests/tmux-reap-test.sh
#
# tmux ignores TMUX_TMPDIR when $TMUX is set, so a test that only set
# TMUX_TMPDIR could still reach (and kill) the operator's real server.
# This test unsets TMUX and TMUX_PANE for its whole run, points
# TMUX_TMPDIR at a scratch dir, and refuses to start unless the server
# socket tmux reports lives in that dir. The only processes it signals are
# `sleep`/bash children it started inside that private server.

# shellcheck disable=SC2015  # A && ok || no: ok never fails
set -uo pipefail

repo_dir="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
reap="$repo_dir/scripts/tmux-reap.sh"

pass=0
fail=0
ok() { printf '  ok    %s\n' "$1"; pass=$(( pass + 1 )); }
no() { printf '  FAIL  %s\n' "$1"; [[ -n "${2:-}" ]] && printf '        %s\n' "$2"; fail=$(( fail + 1 )); }

tmp="$(mktemp -d)"
unset TMUX TMUX_PANE
export TMUX_TMPDIR="$tmp/tmux"
mkdir -p "$TMUX_TMPDIR"

cleanup() {
    # Only ever against the private socket, verified below.
    [[ -n "${priv_sock:-}" ]] && tmux -S "$priv_sock" kill-server 2>/dev/null
    rm -rf -- "$tmp"
}
trap cleanup EXIT

tmux new-session -d -s main -x 80 -y 24 "sleep 600"
priv_sock="$(tmux display-message -p -t main '#{socket_path}')"
if [[ "$priv_sock" != "$tmp/"* ]]; then
    echo "refusing to run: tmux socket $priv_sock is outside the private dir" >&2
    priv_sock=""
    exit 2
fi

exists() { [[ "$(tmux display-message -p -t "$1" '#{pane_id}' 2>/dev/null)" == "$1" ]]; }

printf '== tmux-reap.sh ==\n'

grep -q "Usage:" <<<"$("$reap" --help)" && ok "--help prints usage" || no "--help prints usage"

# A pane that will be reaped, and an innocent bystander in `main`.
victim="$(tmux new-window -d -t main: -P -F '#{pane_id}' "sleep 601")"
bystander="$(tmux new-window -d -t main: -P -F '#{pane_id}' "sleep 602")"

TMUX_PANE="$victim" "$reap" >/dev/null 2>&1; rc=$?
[[ $rc == 0 ]] && ok "reap exits 0" || no "reap exits 0" "rc=$rc"
[[ "$(tmux display-message -p -t "$victim" '#{session_name}')" == reaped ]] \
    && ok "reap moves \$TMUX_PANE into session reaped" || no "reap moves \$TMUX_PANE into session reaped"
[[ "$(tmux display-message -p -t "$bystander" '#{session_name}')" == main ]] \
    && ok "reap leaves other panes where they were" || no "reap leaves other panes where they were"
stamp="$(tmux display-message -p -t "$victim" '#{@reaped_at}')"
[[ "$stamp" =~ ^[0-9]+$ ]] && ok "reap stamps @reaped_at" || no "reap stamps @reaped_at" "'$stamp'"
n="$(tmux list-windows -t =reaped | wc -l)"
[[ "$n" == 1 ]] && ok "reaped holds just the moved pane (placeholder removed)" || no "reaped holds just the moved pane" "windows=$n"
exists "$victim" && ok "young stamped pane survives the sweep" || no "young stamped pane survives the sweep"

# Panes in reaped: one hand-moved without a stamp, one stamped but young,
# one stamped and old, one old-stamped outside reaped.
unstamped="$(tmux new-window -d -t main: -P -F '#{pane_id}' "sleep 603")"
tmux break-pane -d -s "$unstamped" -t =reaped:
outside="$(tmux new-window -d -t main: -P -F '#{pane_id}' "sleep 604")"
tmux set-option -p -t "$outside" @reaped_at 1

term_marker="$tmp/term"
old="$(tmux new-window -d -t main: -P -F '#{pane_id}' \
    "bash -c 'trap \"echo got-term > $term_marker; exit 0\" TERM; sleep 605 & wait'")"
tmux break-pane -d -s "$old" -t =reaped:
tmux set-option -p -t "$old" @reaped_at 1
sleep 1

out="$("$reap" --sweep 2>&1)"
case "$out" in *"Closed $old"*) ok "sweep reports the pane it closed" ;; *) no "sweep reports the pane it closed" "$out" ;; esac
exists "$old" && no "old stamped pane is closed" || ok "old stamped pane is closed"
[[ -s "$term_marker" ]] && ok "the pane's process got SIGTERM" || no "the pane's process got SIGTERM"
for p in "$victim" "$unstamped" "$bystander" "$outside"; do
    exists "$p" \
        && ok "sweep leaves $p alone" || no "sweep leaves $p alone"
done

# --grace: a young stamp is closed once the grace is shortened to 0, but
# the unstamped pane and the pane outside reaped still are not.
"$reap" --sweep --grace 0 >/dev/null 2>&1
exists "$victim" && no "--grace 0 closes a stamped pane" || ok "--grace 0 closes a stamped pane"
for p in "$unstamped" "$bystander" "$outside"; do
    exists "$p" \
        && ok "--grace 0 still leaves $p alone" || no "--grace 0 still leaves $p alone"
done

# The signal goes to the pane's foreground job, not just the pane's shell:
# an interactive shell whose child traps TERM while the shell itself does not.
fg_marker="$tmp/fg-term"
fgjob="$(tmux new-window -d -t main: -P -F '#{pane_id}' \
    "bash -ic 'bash -c \"trap \\\"echo got > $fg_marker; exit 0\\\" TERM; sleep 607 & wait\"; sleep 608'")"
tmux break-pane -d -s "$fgjob" -t =reaped:
tmux set-option -p -t "$fgjob" @reaped_at 1
sleep 1
"$reap" --sweep >/dev/null 2>&1
[[ -s "$fg_marker" ]] && ok "the foreground job under an interactive shell got SIGTERM" \
    || no "the foreground job under an interactive shell got SIGTERM"

# A process that ignores SIGTERM is closed by kill-pane after --term-wait.
stubborn="$(tmux new-window -d -t main: -P -F '#{pane_id}' "bash -c 'trap \"\" TERM; sleep 606; sleep 606'")"
tmux break-pane -d -s "$stubborn" -t =reaped:
tmux set-option -p -t "$stubborn" @reaped_at 1
sleep 1
"$reap" --sweep --term-wait 2 >/dev/null 2>&1
exists "$stubborn" && no "a SIGTERM-ignoring pane is closed by kill-pane" || ok "a SIGTERM-ignoring pane is closed by kill-pane"

"$reap" --bogus >/dev/null 2>&1 && no "unknown option refused" || ok "unknown option refused"
self="$(tmux new-window -d -t main: -P -F '#{pane_id}' "sleep 609")"
TMUX_PANE="$self" "$reap" --grace 0 >/dev/null 2>&1 && no "--grace without --sweep refused" || ok "--grace without --sweep refused"
[[ "$(tmux display-message -p -t "$self" '#{session_name}')" == main ]] \
    && ok "a refused reap leaves the pane where it was" || no "a refused reap leaves the pane where it was"
env -u TMUX_PANE "$reap" >/dev/null 2>&1 && no "reap without TMUX_PANE refused" || ok "reap without TMUX_PANE refused"

printf '== --delay ==\n'

"$reap" --sweep --delay 5 >/dev/null 2>&1 && no "--delay with --sweep refused" || ok "--delay with --sweep refused"

# --delay blocks for the delay with the pane left where it is, then reaps.
delayed="$(tmux new-window -d -t main: -P -F '#{pane_id}' "sleep 610")"
start=$(date +%s)
TMUX_PANE="$delayed" "$reap" --delay 2 >/dev/null 2>&1 &
bg=$!
sleep 1
[[ "$(tmux display-message -p -t "$delayed" '#{session_name}')" == main ]] \
    && ok "the pane stays put during the delay" || no "the pane stays put during the delay"
wait "$bg"; rc=$?
elapsed=$(( $(date +%s) - start ))
[[ $rc == 0 && $elapsed -ge 2 ]] && ok "--delay blocks for the delay" || no "--delay blocks for the delay" "rc=$rc elapsed=${elapsed}s"
[[ "$(tmux display-message -p -t "$delayed" '#{session_name}')" == reaped ]] \
    && ok "the pane is reaped after the delay" || no "the pane is reaped after the delay"

# Killing the waiting command cancels the reap.
kept="$(tmux new-window -d -t main: -P -F '#{pane_id}' "sleep 611")"
TMUX_PANE="$kept" "$reap" --delay 5 >/dev/null 2>&1 &
bg=$!
sleep 1
kill -TERM "$bg"
wait "$bg" 2>/dev/null
sleep 5
[[ "$(tmux display-message -p -t "$kept" '#{session_name}')" == main ]] \
    && ok "killing the wait cancels the reap" || no "killing the wait cancels the reap"
[[ -z "$(tmux display-message -p -t "$kept" '#{@reaped_at}')" ]] \
    && ok "a cancelled reap stamps nothing" || no "a cancelled reap stamps nothing"

printf '== --after-pid ==\n'

session_of() { tmux display-message -p -t "$1" '#{session_name}' 2>/dev/null; }

# The reap waits for every named process, not just the first to exit.
sleep 3 & w1=$!
sleep 7 & w2=$!
after="$(tmux new-window -d -t main: -P -F '#{pane_id}' "sleep 612")"
TMUX_PANE="$after" "$reap" --after-pid "$w1" --after-pid "$w2" >"$tmp/after.out" 2>&1 &
bg=$!
sleep 1
[[ "$(session_of "$after")" == main ]] \
    && ok "--after-pid: no reap while both processes run" || no "--after-pid: no reap while both processes run"
wait "$w1"
sleep 3
[[ "$(session_of "$after")" == main ]] \
    && ok "--after-pid: no reap after only one process exited" || no "--after-pid: no reap after only one process exited" "$(cat "$tmp/after.out")"
wait "$w2"
wait "$bg"; rc=$?
[[ $rc == 0 && "$(session_of "$after")" == reaped ]] \
    && ok "--after-pid: reaped once every process exited" || no "--after-pid: reaped once every process exited" "rc=$rc $(cat "$tmp/after.out")"
[[ "$(tmux display-message -p -t "$after" '#{@reaped_at}')" =~ ^[0-9]+$ ]] \
    && ok "--after-pid: the reap stamps @reaped_at" || no "--after-pid: the reap stamps @reaped_at"

# An exited process its parent has not collected yet (a zombie) is done.
# (bash collects its own children at once, so a non-waiting parent makes one.)
zfifo="$tmp/zombie"
mkfifo "$zfifo"
python3 -c 'import os, sys, time
p = os.fork()
if p == 0:
    time.sleep(1)
    os._exit(0)
print(p, flush=True)
time.sleep(30)' >"$zfifo" &
zparent=$!
read -r zpid <"$zfifo"
zomb="$(tmux new-window -d -t main: -P -F '#{pane_id}' "sleep 613")"
TMUX_PANE="$zomb" timeout 20 "$reap" --after-pid "$zpid" >/dev/null 2>&1; rc=$?
[[ "$(awk '{print $3}' "/proc/$zpid/stat" 2>/dev/null)" == Z ]] \
    && ok "--after-pid: the zombie test made a zombie" || no "--after-pid: the zombie test made a zombie"
kill "$zparent" 2>/dev/null; wait "$zparent" 2>/dev/null
[[ $rc == 0 && "$(session_of "$zomb")" == reaped ]] \
    && ok "--after-pid: a zombie counts as exited" || no "--after-pid: a zombie counts as exited" "rc=$rc"

# A pid that does not exist at start is refused, naming it; nothing reaped.
sleep 0 & gone=$!
wait "$gone"
alive_w=""; sleep 30 & alive_w=$!
typo="$(tmux new-window -d -t main: -P -F '#{pane_id}' "sleep 614")"
out="$(TMUX_PANE="$typo" timeout 20 "$reap" --after-pid "$alive_w" --after-pid "$gone" 2>&1)"; rc=$?
[[ $rc != 0 && $rc != 124 ]] && ok "--after-pid: a missing pid is refused" || no "--after-pid: a missing pid is refused" "rc=$rc"
[[ "$out" == *"$gone"* ]] && ok "--after-pid: the refusal names the pid" || no "--after-pid: the refusal names the pid" "$out"
[[ "$(session_of "$typo")" == main && -z "$(tmux display-message -p -t "$typo" '#{@reaped_at}')" ]] \
    && ok "--after-pid: a refused reap reaps nothing" || no "--after-pid: a refused reap reaps nothing"
kill "$alive_w" 2>/dev/null; wait "$alive_w" 2>/dev/null

TMUX_PANE="$typo" timeout 20 "$reap" --sweep --after-pid "$$" >/dev/null 2>&1; rc=$?
[[ $rc != 0 && $rc != 124 ]] && ok "--after-pid with --sweep refused" || no "--after-pid with --sweep refused" "rc=$rc"
for bad in 0 -5 abc ""; do
    TMUX_PANE="$typo" timeout 20 "$reap" --after-pid "$bad" >/dev/null 2>&1; rc=$?
    [[ $rc != 0 && $rc != 124 ]] && ok "--after-pid '$bad' refused" || no "--after-pid '$bad' refused" "rc=$rc"
done
[[ "$(session_of "$typo")" == main ]] \
    && ok "--after-pid: bad arguments reap nothing" || no "--after-pid: bad arguments reap nothing"

# Killing the waiting command cancels the reap; the watched process lives on.
sleep 60 & w3=$!
kept2="$(tmux new-window -d -t main: -P -F '#{pane_id}' "sleep 615")"
TMUX_PANE="$kept2" "$reap" --after-pid "$w3" >/dev/null 2>&1 &
bg=$!
sleep 1
kill -TERM "$bg"
wait "$bg" 2>/dev/null
kill -0 "$w3" 2>/dev/null && ok "--after-pid never signals the watched process" || no "--after-pid never signals the watched process"
kill "$w3" 2>/dev/null; wait "$w3" 2>/dev/null
sleep 3
[[ "$(session_of "$kept2")" == main ]] \
    && ok "--after-pid: killing the wait cancels the reap" || no "--after-pid: killing the wait cancels the reap"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
(( fail == 0 ))
