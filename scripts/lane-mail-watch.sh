#!/bin/bash
# lane-mail-watch.sh -- :approved: Emit a line per new lane-mail message for a lane
#
# Usage: lane-mail-watch.sh <lane> [--interval SECS] [--once|--wait]
#
# The receiver half of lane-mail push: a lane's current session gets woken
# when mail lands, while senders keep addressing the lane name with no
# handle to any session.
#
# A session watching its own lane uses --wait, run as a background Bash
# command -- not a Monitor, which expires on a timer and has to be re-armed
# even when nothing arrived:
#
#   Bash({command: "lane-mail-watch.sh frontend --wait",
#         run_in_background: true})
#
# --wait blocks until the lane's unread view is non-empty, prints one line
# per unread message, then exits 0 -- there is no timeout. Mail already
# unread at launch is printed at once. Relaunch contract: mark the messages
# you handled `seen` BEFORE relaunching --wait, or it fires again at once on
# the same ids.
#
# Streaming mode (the default, without --wait) is for dashboards, tests and
# other long-lived readers: it scans the unread inbox every --interval
# seconds (default 15) and prints one line per message id not yet printed,
# including anything already unread at startup -- an armed watch over a
# non-empty inbox must say so rather than sit silent. A message read and
# marked seen between scans is never printed, which is the point of
# scanning the unread view instead of the raw store. A scan failure prints
# one error line and keeps looping (the store may be mid-write); --once
# does a single scan and exits, for tests and ad-hoc checks. A trap to
# avoid: `lane-mail-watch.sh <lane> | head -1` is not a substitute for
# --wait -- the streaming watcher prints nothing while no mail arrives, so
# head never takes SIGPIPE and the pipeline never ends.
#
# A scan failure in --wait mode counts toward a consecutive-failure limit:
# on the 5th failure in a row it prints the error line and exits 1, so a
# broken store wakes the session instead of hanging it silently. --wait
# combined with --once is refused (exit 2).
#
# A --wait watcher started by a session registered to <lane> (see "Session
# registrations" in lane-mail-lib.sh) is owned by that session: it also
# exits when the session gives the lane up, so a session that unregistered
# at handoff is not woken for mail that now belongs to its successor. On
# each poll it re-reads the session's registration; once it is gone, or
# names another lane, on two polls in a row, the watcher prints one line
# saying so and exits 3. Exit 3 means: do NOT relaunch the watcher. Unread
# mail on the same poll wins (printed, exit 0); if by then the registration
# already reads as released (two checks, as for exit 3), a last line after
# the mail says the session no longer holds <lane> and the mail is its
# successor's -- do not act on it, do not relaunch. A registration that cannot
# be read, or a registry directory that cannot be searched, never counts
# as gone -- a false exit would leave a live lane deaf -- and the watcher
# keeps waiting. Without a session id, or when the session is not
# registered to <lane> at startup (an operator's terminal, a test, a
# dashboard), the watcher never exits 3 -- so a session that is not
# registered to <lane> must not launch --wait for it: such a watcher would
# wake it for the lane's mail indefinitely. Streaming mode and --once do
# not look at registrations.
#
# Exit codes (--wait): 0 mail printed; 1 the scan failed 5 times in a row;
# 2 usage error; 3 this session no longer holds <lane>, do not relaunch.

set -euo pipefail

script_dir="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
# shellcheck disable=SC1091  # plain shellcheck cannot follow it; use -x
source "$script_dir/lane-mail-lib.sh"

lane="${1:?Usage: lane-mail-watch.sh <lane> [--interval SECS] [--once|--wait]}"
shift
interval=15
once=0
wait_mode=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --interval)
            interval="${2:?--interval requires seconds}"
            shift 2
            ;;
        --once)
            once=1
            shift
            ;;
        --wait)
            wait_mode=1
            shift
            ;;
        *)
            echo "lane-mail-watch: unknown option '$1'" >&2
            exit 2
            ;;
    esac
done
if [[ ! "$lane" =~ ^[a-z0-9][a-z0-9-]*$ ]]; then
    echo "lane-mail-watch: bad lane name '$lane'" >&2
    exit 2
fi
if (( wait_mode )) && (( once )); then
    echo "lane-mail-watch: --wait and --once are mutually exclusive" >&2
    exit 2
fi

scan_err="$(mktemp)"
trap 'rm -f -- "$scan_err"' EXIT

# Sets $unread to the inbox TSV. Only stdout is parsed: a warning on stderr
# from a scan that succeeded (a getcwd error from a deleted cwd, say) would
# otherwise read as a "new" mail line. On failure $unread holds the error.
scan_inbox() {
    if unread="$(lane-mail.sh inbox "$lane" 2>"$scan_err")"; then
        return 0
    fi
    unread="$(cat -- "$scan_err")${unread:+ $unread}"
    return 1
}

# Prints the registration file of the calling session when that session is
# registered to $lane right now; prints nothing otherwise.
owned_reg_file() {
    local sid file
    sid="$(lane_mail_session_id)"
    [[ -n "$sid" && "$sid" != */* && "$sid" != .* ]] || return 0
    file="$(lane_mail_lanes_dir)/$sid"
    [[ -f "$file" ]] && lane_mail_reg_read "$file" || return 0
    # shellcheck disable=SC2154  # set by lane_mail_reg_read (lane-mail-lib.sh)
    [[ "$lm_reg_lane" == "$lane" ]] || return 0
    printf '%s' "$file"
}

# For an owned watcher: returns 0 when registration $1 is positively gone
# or names another lane, 1 when it still names $lane, 2 when that cannot be
# told (registry unsearchable, a read error) -- never "gone" on doubt.
reg_released() {
    local file="$1" dir
    dir="$(dirname -- "$file")"
    [[ -d "$dir" && -x "$dir" ]] || return 2
    if [[ ! -e "$file" ]]; then
        # Re-check the directory: it may have vanished meanwhile.
        [[ -d "$dir" && -x "$dir" ]] || return 2
        return 0
    fi
    lane_mail_reg_read "$file" || return 2
    [[ "$lm_reg_lane" != "$lane" ]] || return 1
    return 0
}

# For an owned watcher that found mail: returns 0 when the registration
# reads as released on two checks in a row -- the previous poll's and this
# one, or this one and a re-check a moment later -- the same two-check rule
# as exit 3, since a false "released" would tell a live session to go deaf.
mail_after_release() {
    local rc=0
    reg_released "$owned_file" || rc=$?
    (( rc == 0 )) || return 1
    (( released_count >= 1 )) && return 0
    sleep 0.5
    rc=0
    reg_released "$owned_file" || rc=$?
    (( rc == 0 ))
}

if (( wait_mode )); then
    fail_count=0
    owned_file="$(owned_reg_file)"
    released_count=0
    while :; do
        if scan_inbox; then
            fail_count=0
            if [[ -n "$unread" ]]; then
                while IFS=$'\t' read -r mid _tid _pos from subject; do
                    [[ -n "$mid" ]] || continue
                    printf '[lane-mail] @%s new: %s -- %s (id %s)\n' "$lane" "$from" "$subject" "$mid"
                done <<<"$unread"
                # Mail still wins, but mail landing just after the session
                # gave the lane up is its successor's: say so, or the old
                # session follows the relaunch contract and, now unowned,
                # watches the lane for good.
                if [[ -n "$owned_file" ]] && mail_after_release; then
                    printf '[lane-mail] @%s: this session no longer holds @%s; the mail above is for its successor; do not act on it, do not relaunch the watcher\n' "$lane" "$lane"
                fi
                exit 0
            fi
        else
            fail_count=$(( fail_count + 1 ))
            if (( fail_count >= 5 )); then
                printf '[lane-mail] @%s: inbox scan failed: %s\n' "$lane" "$unread"
                exit 1
            fi
        fi
        if [[ -n "$owned_file" ]]; then
            rc=0
            reg_released "$owned_file" || rc=$?
            if (( rc == 0 )); then
                released_count=$(( released_count + 1 ))
                if (( released_count >= 2 )); then
                    printf '[lane-mail] @%s: this session no longer holds @%s; watcher exiting, do not relaunch it\n' "$lane" "$lane"
                    exit 3
                fi
            else
                released_count=0
            fi
        fi
        sleep "$interval"
    done
fi

declare -A printed=()
while :; do
    if scan_inbox; then
        while IFS=$'\t' read -r mid _tid _pos from subject; do
            [[ -n "$mid" ]] || continue
            [[ -n "${printed[$mid]:-}" ]] && continue
            printed[$mid]=1
            printf '[lane-mail] @%s new: %s -- %s (id %s)\n' "$lane" "$from" "$subject" "$mid"
        done <<<"$unread"
    else
        printf '[lane-mail] @%s: inbox scan failed: %s\n' "$lane" "$unread"
    fi
    (( once )) && exit 0
    sleep "$interval"
done
