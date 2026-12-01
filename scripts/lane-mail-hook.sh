#!/bin/bash
# lane-mail-hook.sh -- Surface unread lane mail between turns
#
# Usage (as Claude Code or agy hooks, not run by hand):
#   lane-mail-hook.sh prompt      # Claude UserPromptSubmit: unread banner
#   lane-mail-hook.sh stop        # Claude Stop: block idling on unread mail
#   lane-mail-hook.sh agy-prompt  # agy PreInvocation: the same banner
#   lane-mail-hook.sh agy-stop    # agy Stop: the same nudge
#
# Wiring for both harnesses: docs/permissions.md, "Hooks: lane-mail, ...".
#
# Reads the hook JSON on stdin for session_id and looks up the lane that
# `lane-mail.sh register <lane>` recorded for it; a session_id that is not a
# plain id (letters, digits, `_`, `-`) is ignored, so it never names a path
# outside the registry. Sessions with no registration exit silently -- the
# cost of these global hooks for an ordinary session is sourcing
# lane-mail-lib.sh, one jq and one file stat.
#
# Every run by a registered session also marks it seen: the registration's
# mtime is its last-seen time (`lane-mail.sh lanes`). A registration whose
# recorded owner process is not alive -- one written before owners were
# recorded, or a session resumed in a new process -- is rewritten with this
# session's Claude Code process (see "Session registrations" in
# lane-mail-lib.sh). Both are best-effort: a failure there never fails the
# hook or changes what it prints.
#
# prompt mode emits a short banner (message count plus one line per unread
# message) that Claude Code injects as context. Deliberately count+subjects
# only, never bodies: the session pulls a thread with `lane-mail.sh tree`
# when it decides to act, so mail volume cannot flood session context.
#
# stop mode blocks the stop (decision=block) so the session processes its
# inbox before going idle -- the interactive analog of a fleet wake. It
# never blocks when stop_hook_active is set, so one nudge per natural stop
# and no hook loop; a session that judges a message non-actionable must
# still `lane-mail.sh seen` it, or the next natural stop re-nudges.
#
# The agy-* modes are the same logic for the Antigravity CLI's hooks, whose
# stdin is camelCase JSON: the session id is conversationId (the same
# plain-id check as session_id). agy-prompt runs on PreInvocation, which
# fires before every model call of a turn, so it acts only on the first
# (invocationNum 0) and injects the banner as
#   {"injectSteps": [{"systemMessage": {"systemMessage": "<banner>"}}]}
# agy-stop never blocks a continuation (continuationActive true) and
# blocks only a turn that ended for want of a tool call (terminationReason
# NO_TOOL_CALL; never ERROR, USER_CANCELED, MAX_* and the like), with
#   {"decision": "continue", "reason": "<same text as stop mode>"}
# An agy mode prints exactly one JSON object on stdout and exits 0 on every
# path -- `{}` when it has nothing to say, including no registration, a bad
# conversationId, unreadable input or an error -- since agy reads the
# hook's stdout as its answer.

set -euo pipefail

script_dir="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
have_lib=0
# shellcheck disable=SC1091  # plain shellcheck cannot follow it; use -x
source "$script_dir/lane-mail-lib.sh" 2>/dev/null && have_lib=1

LANES_DIR="/tmp/claude-$(id -u)/lane-mail-lanes"

mode="${1:-}"
case "$mode" in
    prompt|stop) agy=0 ;;
    agy-prompt|agy-stop)
        agy=1
        # Exactly one JSON object on stdout, whatever path ends the run.
        answered=0
        # shellcheck disable=SC2034  # read by the EXIT trap
        answer() { printf '%s\n' "$1"; answered=1; }
        trap '(( answered )) || printf "{}\n"; exit 0' EXIT
        ;;
    *)
        echo "lane-mail-hook: mode must be 'prompt', 'stop', 'agy-prompt' or 'agy-stop'" >&2
        exit 2
        ;;
esac

input="$(cat)"
if (( agy )); then
    sid="$(jq -r '.conversationId // empty' <<<"$input")"
else
    sid="$(jq -r '.session_id // empty' <<<"$input")"
fi
# A plain id only: the hook writes $LANES_DIR/$sid, so no path may slip in.
[[ "$sid" =~ ^[A-Za-z0-9][A-Za-z0-9_-]*$ && -f "$LANES_DIR/$sid" ]] || exit 0
lane=""
IFS= read -r lane < "$LANES_DIR/$sid" || [[ -n "$lane" ]] || exit 0
[[ "$lane" =~ ^[a-z0-9][a-z0-9-]*$ ]] || exit 0

# Last seen: this turn. A registration whose recorded owner is not this
# session's live process (one written before owners were recorded, or a
# session resumed in a new process) is rewritten with the current one.
refresh_registration() {
    local f="$LANES_DIR/$sid"
    if (( have_lib )) && lane_mail_reg_read "$f" && ! lane_mail_reg_live; then
        lane_mail_reg_write "$f" "$lane" existing
    else
        touch -c -- "$f"
    fi
}
refresh_registration 2>/dev/null || true

# PreInvocation fires before every model call; the banner is for the first.
if [[ "$mode" == agy-prompt ]]; then
    [[ "$(jq -r '.invocationNum // empty' <<<"$input")" == 0 ]] || exit 0
fi

# TSV per unread message: mid, thread, To|Cc, from, subject.
unread="$(lane-mail.sh inbox "$lane" 2>/dev/null || true)"
[[ -n "$unread" ]] || exit 0
count="$(wc -l <<<"$unread")"

summary=""
while IFS=$'\t' read -r mid _tid _pos from subject; do
    [[ -n "$mid" ]] || continue
    summary+="  ${from} -- ${subject} (id ${mid})"$'\n'
done <<<"$unread"

if [[ "$mode" == "prompt" ]]; then
    printf '[lane-mail] @%s: %s unread message(s):\n%s' "$lane" "$count" "$summary"
    printf 'Read with: lane-mail.sh tree <thread-id> (or show <id>); mark processed with: lane-mail.sh seen %s <id>...\n' "$lane"
    exit 0
fi
if [[ "$mode" == agy-prompt ]]; then
    # The prompt-mode banner, verbatim.
    printf -v banner '[lane-mail] @%s: %s unread message(s):\n%sRead with: lane-mail.sh tree <thread-id> (or show <id>); mark processed with: lane-mail.sh seen %s <id>...\n' \
        "$lane" "$count" "$summary" "$lane"
    out="$(jq -cn --arg b "$banner" '{injectSteps: [{systemMessage: {systemMessage: $b}}]}')"
    answer "$out"
    exit 0
fi

# stop mode: never block a continuation that a stop hook already produced.
if (( agy )); then
    active="$(jq -r '.continuationActive // false' <<<"$input")"
    [[ "$active" == "true" ]] && exit 0
    # Only a turn the model ended by itself; never an error, a cancel or a cap.
    [[ "$(jq -r '.terminationReason // empty' <<<"$input")" == NO_TOOL_CALL ]] || exit 0
else
    active="$(jq -r '.stop_hook_active // false' <<<"$input")"
    [[ "$active" == "true" ]] && exit 0
fi

reason="@${lane} has ${count} unread lane-mail message(s):
${summary}Process them before idling: lane-mail.sh inbox ${lane} for the list, lane-mail.sh tree <thread-id> to read a thread, then lane-mail.sh seen ${lane} <id>... for every message you have handled (including ones needing no action). If a message needs the user, say so and stop after marking it seen."
if (( agy )); then
    out="$(jq -cn --arg reason "$reason" '{decision: "continue", reason: $reason}')"
    answer "$out"
else
    jq -n --arg reason "$reason" '{decision: "block", reason: $reason}'
fi
