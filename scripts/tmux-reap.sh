#!/usr/bin/env bash
# tmux-reap.sh — Retire the caller's tmux pane, and close retired panes
# once they are old enough.
#
# Usage:
#   tmux-reap.sh                          reap $TMUX_PANE, then sweep
#   tmux-reap.sh --delay SECS             same, after waiting SECS
#   tmux-reap.sh --after-pid PID [--after-pid PID ...] [--delay SECS]
#                                         same, once every PID has exited
#   tmux-reap.sh --sweep [--grace SECS]   sweep only
#   tmux-reap.sh -h | --help
#
# Options:
#   --delay SECS      wait SECS in the foreground, then reap, so the pane's
#                     last words stay readable meanwhile. The caller's own
#                     running-command timer is the countdown; interrupting
#                     the command cancels the reap.
#   --after-pid PID   wait until process PID has exited before the delay
#                     and the reap; repeatable, the reap waits for all of
#                     them. Each PID must exist at start (else exit 1,
#                     nothing reaped).
#   --grace SECS      for --sweep: close panes reaped at least SECS ago
#                     (default 10800, 3h).
#   --term-wait SECS  for --sweep: how long to wait after SIGTERM before
#                     falling back to kill-pane (default 30).
#
# Reaping moves the caller's own pane ($TMUX_PANE, nothing else) into the
# tmux session `reaped` as a window of its own (`tmux break-pane -d`, the
# session is created detached on first use), and stamps the pane with the
# user option @reaped_at = the reap epoch time. The session keeps running
# in the background; nothing is closed yet. Every reap then runs a sweep,
# so no timer is needed.
#
# The sweep considers ONLY panes in session `reaped` that carry a numeric
# @reaped_at older than the grace. A pane outside `reaped`, or in it
# without a stamp (someone moved it there by hand), is never touched: this
# script kills processes on the host, so that is the safety property. For
# each such pane it sends SIGTERM to the pane's foreground process group
# (the claude/codex process, not just the shell), waits up to --term-wait
# seconds for it to exit, then kill-pane if the pane still exists, and
# reports what it closed. SIGTERM because Claude Code has no documented way
# to ask an interactive session to exit from outside; its transcript is
# saved continuously, so a signal loses nothing already shown.
#
# It never sends keys into any pane.
#
# --after-pid arms a reap at handoff time for a session whose own work (a
# long test run, say) is still going: run it as a background command and
# the pane is retired once that work ends, without the session having to
# remember. Each PID's start time (/proc/<pid>/stat field 22) is recorded
# at launch, and a PID counts as exited once /proc/<pid> is gone, its
# start time changed (the PID was reused), or it is a zombie. It polls
# every 2 seconds and never signals the named processes. A PID that does not exist at launch
# is refused rather than ignored: a typo would otherwise reap a pane whose
# real work is still running, and the later sweep would SIGTERM that work.
# Interrupting the command cancels the reap, as with --delay.

set -euo pipefail

session=reaped
grace=10800
grace_set=
term_wait=30
mode=reap
delay=0
after_pids=()

usage() { sed -n '2,/^$/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//; /^$/d'; }

num() {
    if [[ ! "${2:-}" =~ ^[0-9]+$ ]]; then
        echo "Error: $1 needs whole seconds" >&2
        exit 1
    fi
}

while (( $# )); do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --sweep) mode=sweep; shift ;;
        --grace) num --grace "${2:-}"; grace="$2"; grace_set=1; shift 2 ;;
        --term-wait) num --term-wait "${2:-}"; term_wait="$2"; shift 2 ;;
        --delay) num --delay "${2:-}"; delay="$2"; shift 2 ;;
        --after-pid)
            if [[ ! "${2:-}" =~ ^[1-9][0-9]{0,9}$ ]]; then
                echo "Error: --after-pid needs a positive process id" >&2
                exit 1
            fi
            after_pids+=("$2"); shift 2 ;;
        *) echo "Unknown option: $1" >&2; exit 1 ;;
    esac
done

# A reap's own sweep runs inside the session being reaped: a short grace
# there would SIGTERM the caller itself.
if [[ "$mode" == reap && -n "$grace_set" ]]; then
    echo "Error: --grace applies to --sweep only" >&2
    exit 1
fi
if [[ "$mode" == sweep && "$delay" != 0 ]]; then
    echo "Error: --delay applies to a reap, not --sweep" >&2
    exit 1
fi
if [[ "$mode" == sweep && ${#after_pids[@]} -gt 0 ]]; then
    echo "Error: --after-pid applies to a reap, not --sweep" >&2
    exit 1
fi

# Start time (field 22 of /proc/<pid>/stat) of pid $1, followed by " Z"
# when it is a zombie (its work is over, only its parent has not collected
# it yet); fails when there is no such process. The command name (field 2)
# may hold spaces and parens, so fields are counted from after its paren.
proc_start() {
    local s
    local -a f
    { IFS= read -r s < "/proc/$1/stat"; } 2>/dev/null || return 1
    read -ra f <<<"${s##*) }"
    [[ -n "${f[19]:-}" ]] || return 1
    printf '%s' "${f[19]}"
    [[ "${f[0]}" != Z ]] || printf ' Z'
}

# Session name of a pane id, empty if the pane is gone. (display-message -t
# on a vanished id falls back to some current pane, so look the id up.)
pane_session() {
    tmux list-panes -a -F '#{pane_id} #{session_name}' 2>/dev/null |
        awk -v p="$1" '$1 == p { print $2; exit }'
}

reap() {
    local pane="${TMUX_PANE:?TMUX_PANE must be set: this reaps the calling pane}"
    if [[ ! "$pane" =~ ^%[0-9]+$ ]]; then
        echo "Error: unexpected TMUX_PANE '$pane'" >&2
        exit 1
    fi
    if [[ "$(pane_session "$pane")" != "$session" ]]; then
        local placeholder=""
        if ! tmux has-session -t "=$session" 2>/dev/null; then
            placeholder=$(tmux new-session -d -s "$session" -P -F '#{window_id}')
        fi
        tmux break-pane -d -s "$pane" -t "=$session:"
        tmux set-option -p -t "$pane" @reaped_at "$(date +%s)"
        [[ -z "$placeholder" ]] || tmux kill-window -t "$placeholder"
        echo "Reaped $pane into session $session."
    fi
}

sweep() {
    tmux has-session -t "=$session" 2>/dev/null || return 0
    local now pane pid stamp pgid i closed=0
    now=$(date +%s)
    while read -r pane pid stamp; do
        [[ "$stamp" =~ ^[0-9]+$ ]] || continue
        (( now - stamp >= grace )) || continue
        # Ids are server-wide: confirm the pane is still in `reaped`.
        [[ "$(pane_session "$pane")" == "$session" ]] || continue
        pgid=$(ps -o tpgid= -p "$pid" 2>/dev/null | tr -d ' ' || true)
        if [[ "$pgid" =~ ^[0-9]+$ ]] && (( pgid > 1 )); then
            kill -TERM -- "-$pgid" 2>/dev/null || true
            for (( i = 0; i < term_wait; i++ )); do
                [[ -n "$(pane_session "$pane")" ]] || break
                kill -0 -- "-$pgid" 2>/dev/null || break
                sleep 1
            done
        fi
        if [[ "$(pane_session "$pane")" == "$session" ]]; then
            tmux kill-pane -t "$pane" 2>/dev/null || true
        fi
        echo "Closed $pane (reaped $(( now - stamp ))s ago)."
        closed=$(( closed + 1 ))
    done < <(tmux list-panes -s -t "=$session" -F '#{pane_id} #{pane_pid} #{@reaped_at}' 2>/dev/null)
    (( closed > 0 )) || echo "Nothing to close in session $session."
}

if [[ "$mode" == reap && ${#after_pids[@]} -gt 0 ]]; then
    : "${TMUX_PANE:?TMUX_PANE must be set: this reaps the calling pane}"
    declare -A after_start=()
    for p in "${after_pids[@]}"; do
        if ! after_start[$p]=$(proc_start "$p"); then
            echo "Error: --after-pid $p: no such process; nothing reaped" >&2
            exit 1
        fi
        after_start[$p]="${after_start[$p]% Z}"
    done
    while :; do
        waiting=0
        for p in "${!after_start[@]}"; do
            if [[ "$(proc_start "$p" || true)" == "${after_start[$p]}" ]]; then
                waiting=1
                break
            fi
        done
        (( waiting )) || break
        sleep 2
    done
fi

if [[ "$mode" == reap && "$delay" != 0 ]]; then
    : "${TMUX_PANE:?TMUX_PANE must be set: this reaps the calling pane}"
    sleep "$delay"
fi

[[ "$mode" == sweep ]] || reap
sweep
