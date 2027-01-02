#!/bin/bash
# lane-mail.sh -- :approved: Agent mail between lane sessions
#
# Usage: lane-mail.sh register <lane> [--about "<text>"] [--dir <abs-path>] [--world <w>]
#        lane-mail.sh describe <lane> "<text>"     ("" clears; "-" reads stdin)
#        lane-mail.sh registration
#        lane-mail.sh unregister
#        lane-mail.sh lane-for <abs-path>           (the directory->lane table)
#        lane-mail.sh set-lane-for <abs-path> <lane>
#        lane-mail.sh set-world <lane> <world>      ("" clears)
#        lane-mail.sh send|reply|show|tree|list|inbox|seen [args...]
#        lane-mail.sh send --to @lane:host ...     (another host, over ssh)
#        lane-mail.sh send --to @all ...           (every lane on this host)
#        lane-mail.sh lanes [--world <w>]           (the lanes there are)
#        lane-mail.sh wrap <lane> --into <major>
#        lane-mail.sh unwrap <lane>
#        lane-mail.sh lineage [--json]
#        lane-mail.sh kv get|set|del|list ...      (shared key/value store)
#
# `lanes` prints one `<source><TAB><lane><TAB><description><TAB><last seen><TAB><world>`
# line per lane: `live` (a session that registered it is still running),
# `stale` (registered, but no registering session is still running --
# registrations are never cleaned up), `mailbox`, `remote` (`lane:host` that
# has written here) and `peer` (a host). The third column is the lane's
# description (below), empty when unset and always empty for `remote` and
# `peer`. The fourth is when a session of a `live` or `stale` lane was last
# seen (local `YYYY-MM-DD HH:MM`, the latest of its registrations), empty for
# the other sources. The fifth is the world (below), empty when unset and
# always empty for `remote` and `peer`. Read the first fields and ignore the
# rest if you do not want them. `list` lists messages, not lanes.
#
# `send` and `reply` never refuse or hold mail over liveness, but for each
# local recipient lane (`@lane`, or `@lane:<this host>`) that is registered
# with no live session they print, after delivering, one stderr line
#   lane-mail: @x: registered but no live session (last seen <when>); mail will wait
# with the exit status unchanged. A lane never registered (mailbox-only), a
# remote `@lane:host`, @noreply and the sender's own lane are not checked.
#
# `send` without --from, run from a session registered to a lane, sends as
# that lane: its mail must not lose its sender because a `--from` was left
# off. Outside a registered session it stays one-way mail from @noreply,
# as does an explicit `--from @noreply`. `reply` always needs --from.
#
# Broadcast. `@all` in --to or --cc of `send` or `reply` reaches every local
# lane that `lanes` lists as `live`, `stale` or `mailbox` -- a parked lane
# sees it when its next session resumes -- except @noreply and the sender's
# own lane; never a `remote` or `peer` row. The stored To/Cc keeps the
# literal `@all`, so a reader sees it was a broadcast; the lanes it reached
# are fixed at send time (a lane that appears later does not get it) and
# recorded in an `X-Lane-Broadcast: @b, @c` header, which only this command
# writes (`--header` naming it is refused). Each recipient's `inbox` lists
# the message as if it had been addressed to it, so the watcher and the
# unread-mail hook wake it unchanged, and a lane named explicitly as well
# gets it once. After delivering, stderr says `lane-mail: @all reached
# <lanes>`. Replies go to the sender: reply-all (a `reply` with no --to)
# drops `@all` from the inherited recipients, so a plain reply reaches the
# broadcast's sender plus anyone it named explicitly; a reply meant for
# every lane says `--to @all` or `--cc @all`. Broadcast is local-only:
# `@all:<host>` is refused, while a message naming `@all` and a remote
# `@lane:host` still delivers to that lane as usual (the peer never
# expands it). `register all` is refused. Only this root has it: in the
# fleet store, `@all` is the fleet's own address (docs/agent-mail.md).
#
# A lane may carry a one-line description of what it owns, so a name like
# @alpha is not read as "anything alpha-related" when its owner means one
# repo. `describe <lane> "<text>"` sets it (a leading @ on <lane> is
# accepted; "" clears it; "-" reads the text from stdin, trailing newlines
# dropped); `register <lane> --about "<text>"` does the same while
# registering. Registering without --about leaves an existing description
# alone. The text must be one line: a newline, tab or NUL is refused, as is
# anything over 200 characters. It is stored with the lane's mailbox
# (<root>/agents/<lane>/about), not with the session registration, so it
# survives a handoff replacing the session. Only local lanes have one: a
# `lane:host` is refused, and nothing is synced between hosts.
#
# A local lane's world is one line at <root>/agents/<lane>/world, so it
# survives a session handoff. Worlds match ^[a-z][a-z0-9-]{0,31}$.
# Register with --world <w> to set it; a bad explicit value refuses the
# registration. Without the flag, LANE_MAIL_WORLD_CMD may hold a command
# and its arguments, split on whitespace (no shell quoting or expansion),
# run with stdin from /dev/null and a five-second timeout. Its first
# stdout line supplies the world. Invalid or empty output, a
# failure, or a timeout leaves the world alone and prints one stderr line;
# with neither source, registration leaves it alone silently. Changing a
# recorded world prints the old and new values on stderr. `lanes --world
# <w>` lists only lanes with that exact world. Worlds are per-host.
# `set-world <lane> <world>` sets a lane's world with no session, as
# `describe` sets a description: same validation, same note on a change,
# silent when unchanged; "" clears it (a note names the world removed).
# <lane> accepts a leading @; `lane:host`, `all` and `noreply` are refused,
# and the lane must already be registered or have a mailbox here, so a
# typo cannot create a mailbox nobody owns. It writes no registration.
#
# `wrap <lane> --into <major>` records that an existing local lane was
# folded into another. Both names accept a leading @ and must name a
# registered lane or mailbox; @all and @noreply are reserved. Chains are
# allowed; a cycle, a self-wrap, or a wrap that would put two different
# recorded worlds on one chain is refused -- every chain through <lane>,
# from its first lane to its end, is checked, not just the new pair. The
# check runs at wrap time only: re-registering a chain's unwrapped end
# into another world later is not refused (a wrapped lane cannot be
# registered; see `register` below), and `set-world` can still change any
# lane's world, wrapped or not. The record is <root>/agents/<lane>/wrapped, with the
# major and the wrap time (epoch seconds) separated by a tab. Repeating the
# same link keeps its time; changing the major records a fresh time and
# prints a note on stderr. `unwrap <lane>` removes the link if present.
#
# `lineage` lists wrapped lanes in name order, one line each:
# <lane><TAB><into><TAB><local YYYY-MM-DD HH:MM><TAB><resolved>. Resolved is
# the lane at the end of the chain. `lineage --json` prints one array of
# objects with lane, into, resolved, wrapped_at (ISO 8601 UTC), and world
# (the wrapped lane's world or null). With no links the array is [].
# Wrapped lanes still appear in `lanes`. Mail still goes to the addressed
# lane. After delivery `send` and `reply` say on stderr for each wrapped
# local recipient: lane-mail: @x was wrapped into @y (<local time>); delivered to @x
#
# Key/value store. Sessions on this host sometimes need shared state that
# is not a message ("which lane owns this pull request"). `kv` keeps it,
# under a key-naming convention of the caller's own; lane mail never
# interprets a key or a value.
#
#   kv get <key>              print the value's bytes exactly as stored, no
#                             newline added
#   kv get --json <key>       print {"key":..,"value":..,"version":..}; value
#                             and version come from ONE read of the record,
#                             so the version is safe to pass to --if-version
#   kv set <key> <value>      store; a value of `-` is read from stdin.
#                             Prints the new version.
#   kv set ... --if-version <v>   write only if the key exists at version <v>
#   kv set ... --if-absent        write only if the key does not exist
#                             (the two are mutually exclusive)
#   kv del <key> [--if-version <v>]
#   kv list [--prefix <p>]    the matching keys, sorted, one per line
#   kv list --json [--prefix <p>] one JSON object, key -> value
#
# `--` ends the options, for a value that starts with `--`.
#
# Exit codes: 0 success; 1 the key is absent (get, del; nothing on stdout);
# 2 usage or validation error (bad key, NUL or oversize value, conflicting
# flags); 3 precondition failed (--if-version on a missing key or another
# version, --if-absent on an existing key): stderr names which, and nothing
# was written; 4 the store could not be read or written (a permission or
# disk error, a damaged record): stderr says why, and the outcome of a
# write is unknown, so read again before relying on it.
#
# A key matches ^[A-Za-z0-9@][A-Za-z0-9._:/#@+=-]{0,199}$, so
# `pr:org/repo#2778` and `owner:@lane:host` are keys; a '/' is just a
# character, never a directory. A value is any bytes but NUL, at most 64 KiB
# (65536 bytes). `--json` output decodes values as UTF-8, invalid bytes
# replaced by U+FFFD; plain `get` is the byte-exact read.
#
# A version is an opaque token the store issues, new and unique on every
# write (time plus random), never a per-key counter, so deleting and
# re-creating a key never reissues a version a stale client still holds.
# Never compute one: take it from `set` or `get --json`. The pattern for a
# safe read-modify-write is `get --json`, then `set ... --if-version <v>`,
# retrying from the `get` on exit 3.
#
# The store is <root>/kv (created on first write): one file per key holding
# version and value, named by the key lower-cased with '/' replaced by '%',
# plus '~' and a hex mask of its upper-case positions, so keys that differ
# only in case stay apart on a case-insensitive file system. Writes run
# under one exclusive flock on the store -- a conditional write's check and
# its write under the same hold -- and land by temp-file-then-rename, so the
# lock-free reads never see a torn record. Per-host only: no `@lane:host`
# addressing (a value may contain one as text), no expiry, and no access
# control beyond the filesystem's -- any session can overwrite any key. The
# work is done by lane-mail-kv.py, which this script hands the store path.
#
# `~/.local/state/fork-sandbox/lanes.json` remembers, per project directory,
# the lane last used there: a flat JSON object mapping an absolute directory
# to a lane name. `register <lane> --dir <abs-path>` records that mapping
# (the directory is given by the caller, since neither this script nor $PWD
# reliably knows a session's primary working directory); `lane-for
# <abs-path>` reads it back. `set-lane-for <abs-path> <lane>` makes the
# same write with no session (an operator re-pointing a directory after a
# rename), and writes nothing to the session registry. Its lane accepts a
# leading @, must be a local lane name (`lane:host`, `all` and `noreply`
# are refused, as is a wrapped lane: see `register` below) and need not
# exist yet; clearing an entry is not supported. Both writers refuse a
# relative path; all three treat a trailing slash as not part of the key
# ("/a/b/" and "/a/b" are the same entry; "/" stays "/") and resolve no
# symlinks. This is the only code that touches that file: callers that
# want the mapping go through these verbs, never a direct Read/Write
# of the JSON, so a lock and an atomic rename -- not "last writer wins" --
# settle two sessions registering a directory at nearly the same moment.
#
# The fork-sandbox mail store (fork-sandbox-mail.sh; format and semantics in
# this repo's docs/agent-mail.md), pointed at a root reserved for
# lane-to-lane mail:
#
#   /var/tmp/claude-scratch/lane-mail
#
# A mailbox here (@frontend, @backend, @docs) belongs to a LANE, not to a
# session, so mail survives handoff rolls: the next session in a chain
# reads the same inbox (`lane-mail.sh inbox <lane>`), acts, and marks
# messages seen (`lane-mail.sh seen <lane> <id>...`).
#
# This root must stay separate from the fleet store
# (/var/tmp/claude-scratch/agent-mail): a postmaster delivering against that
# store flags every thread addressing a non-fleet name as needs-operator,
# so lane names there become noise in fleet panels.
#
# The root is fixed on purpose (LANE_MAIL_ROOT in lane-mail-lib.sh). Callers
# never pass it, so the approved invocation surface cannot be pointed at
# another store, and no env-var prefix (which would defeat allowlist
# matching) is ever needed. Writes are bounded to the mail root (including
# the scratch files of an in-flight cross-host send and the `kv` store, both
# under it), the
# per-user lane registry below, and the directory->lane table (lanes.json,
# above).
#
# Other hosts. An address `@lane:host` names a lane on a peer host; a bare
# `@lane` is this host. `send`/`reply` with such a recipient (for a reply,
# including one inherited from the parent by reply-all) deliver it over ssh:
#
#   1. every remote host must be a peer in the peers file
#      (~/.config/fork-sandbox/lane-mail-peers, one `<peer> <ssh destination>`
#      per line); an unknown host is an error naming that file;
#   2. the message is built once, in portable form (every bare address
#      qualified with this host's peer name -- LANE_MAIL_PEER_NAME in
#      ~/.config/fork-sandbox/lane-mail.env, default the short hostname);
#   3. it is delivered to each remote host: `ssh -o BatchMode=yes -o
#      ConnectTimeout=<LANE_MAIL_SSH_TIMEOUT, 10> <destination> lane-mail-serve
#      deliver`, message on stdin. The far side's authorized_keys pins the key
#      to `lane-mail-serve --peer <this host>` (see that script's header), which
#      stamps the sender's host itself;
#   4. only after every delivery succeeded is the SAME message (same id,
#      thread id, headers) stored here, so `show`, `tree` and `reply
#      --reply-to` work on both sides and the far side's reply threads under it.
#
# If any step fails the command exits non-zero with the reason (for ssh, its
# own stderr) and writes nothing here; hosts delivered before a failure are
# named in the error. There is no retry queue -- re-send. A message to several
# hosts is delivered to each, in order. A cross-host message carries
# --attach (fork-sandbox-mail.sh's --emit frames it as a LANE-MAIL-BUNDLE on
# the same stdin stream -- no second connection, no new ssh verb; see
# docs/agent-mail.md, "Lane mail between hosts", for the wire format, the
# caps, and the trust rules the receiving `ingest` applies to it) but no
# grants or review target (refused). A receiving fork-sandbox that predates
# bundle support refuses the whole delivery with an error naming the
# upgrade it needs; nothing is stored, here or there. `--from` must be a
# lane on this host; a send without --from passes, since its `@noreply`
# sentinel is qualified with this host like any other From. Waking is unchanged: the receiving host's watcher and
# unread-mail hook see the message in that host's own store. `inbox` and
# `seen` are always this host's; nothing reads a remote inbox.
#
# `register` maps the calling Claude Code or agy session to its lane mailbox
# in /tmp/claude-$UID/lane-mail-lanes/<session-id> (session id: see
# lane_mail_session_id in lane-mail-lib.sh); the unread-mail hooks
# (lane-mail-hook.sh) read that mapping to surface inbox state between
# turns. Sessions that never register are invisible to the hooks. The file
# also records the session's Claude Code or agy process (the nearest
# ancestor that is the CLI: its pid and start time, plus $TMUX_PANE when set), which is
# what `live` means; the hook refreshes its last-seen time every turn and
# re-records the process when it changed. Format and rules: "Session
# registrations" in lane-mail-lib.sh. `registration` prints the lane alone.
# `register noreply` is refused before anything is written: `@noreply` is
# the store's one-way sender (`send` without --from), and no mailbox may
# answer to it. `register all` (or `@all`) is refused the same way: `@all`
# is the broadcast address.
#
# `register <lane>` (any flags) is refused, before anything is written,
# when <lane> has a wrap record: a retired name being claimed is almost
# always a stale lane-for lookup, and the session should learn the new
# name, not be redirected to it silently. The refusal names the immediate
# major and the end of the chain to register instead:
#   lane-mail: @a was wrapped into @b (<local time>); register c instead, or run 'lane-mail.sh unwrap a' first
# `set-lane-for` refuses a wrapped lane the same way ("point it at c
# instead"), so a directory is never pointed at a retired name. A wrap
# record that exists but cannot be read refuses both too. Both re-check
# under the lane metadata lock and hold it through their writes, so a wrap
# made meanwhile is never overwritten by a stale claim. A lane wrapped
# after it was registered keeps its registration.

set -euo pipefail

script_dir="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
# shellcheck disable=SC1091  # plain shellcheck cannot follow it; use -x
source "$script_dir/lane-mail-lib.sh"
# By path, not PATH: a non-interactive ssh login's PATH lacks the scripts dir.
mail_bin="$script_dir/fork-sandbox-mail.sh"

LANES_DIR="/tmp/claude-$(id -u)/lane-mail-lanes"
LANES_JSON="$HOME/.local/state/fork-sandbox/lanes.json"
BROADCAST="@all"   # the local broadcast address; see the header
WORLD_RE='^[a-z][a-z0-9-]{0,31}$'
work=""    # scratch dir of an in-flight cross-host send; removed on exit

usage() {
    sed -n '2,/^[^#]/{ /^#/s/^# \{0,1\}//p }' "$0"
}

die() {
    echo "lane-mail: $*" >&2
    exit 1
}

validate_world() {
    local LC_ALL=C
    if [[ ! "$1" =~ $WORLD_RE ]]; then
        printf 'lane-mail: invalid world %q (want %s)\n' "$1" "$WORLD_RE" >&2
        return 2
    fi
}

# Reads the first line with a builtin so listing adds no per-lane forks.
read_world() {
    local file="$LANE_MAIL_ROOT/agents/$1/world"
    lane_world=""
    [[ -f "$file" ]] && { IFS= read -r lane_world < "$file" || true; }
    return 0
}

lock_lane_metadata() {
    local fd
    mkdir -p -- "$LANE_MAIL_ROOT" || return
    exec {fd}>>"$LANE_MAIL_ROOT/.lane-metadata.lock" || return
    flock -x "$fd"
}

set_world() (
    local lane="$1" world="$2" dir="$LANE_MAIL_ROOT/agents/$1" tmp
    read_world "$lane"
    [[ "$lane_world" != "$world" ]] || return 0
    mkdir -p -- "$dir"
    tmp="$(mktemp "$dir/.world.XXXXXX")"
    trap 'rm -f -- "$tmp"' EXIT
    printf '%s\n' "$world" > "$tmp"
    mv -f -- "$tmp" "$dir/world"
    if [[ -n "$lane_world" ]]; then
        printf 'lane-mail: @%s world changed: %s -> %s\n' "$lane" "$lane_world" "$world" >&2
    fi
)

world_from_command() {
    local reason status
    local -a argv=()
    # Whitespace split only: the value is never handed to a shell.
    read -r -a argv <<< "$LANE_MAIL_WORLD_CMD"
    # Time the whole pipeline: a child might keep stdout open after the
    # command has exited. Reject NUL before Bash can silently drop it.
    # shellcheck disable=SC2016  # the inner Bash expands its own arguments
    if (( ${#argv[@]} )) && world="$(timeout -k 1s -- 5s bash -o pipefail -c '
        prog="$1"; shift
        "$@" | LC_ALL=C awk "$prog"
    ' bash 'NR == 1 { print (index($0, sprintf("%c", 0)) ? "!" : $0) }' "${argv[@]}" </dev/null 2>/dev/null)"; then
        if validate_world "$world" 2>/dev/null; then return 0; fi
        reason="returned an invalid or empty world"
    else
        status=$?
        case "$status" in
            124|137) reason="timed out" ;;
            *) reason="failed (exit $status)" ;;
        esac
    fi
    echo "lane-mail: LANE_MAIL_WORLD_CMD $reason" >&2
    world=""
}

list_worlds() {
    local line source lane rest lane_world filter="$1"
    while IFS= read -r line; do
        source="${line%%$'\t'*}"
        lane_world=""
        case "$source" in
            live|stale|mailbox)
                rest="${line#*$'\t'}"
                lane="${rest%%$'\t'*}"
                read_world "$lane"
                ;;
        esac
        if [[ -z "$filter" || "$lane_world" == "$filter" ]]; then
            printf '%s\t%s\n' "$line" "$lane_world"
        fi
    done
}

list_lanes() (
    local lister="$1" filter="$2" lock="$LANE_MAIL_ROOT/.lane-metadata.lock" listing fd
    if [[ ! -f "$lock" ]]; then
        listing="$("$lister" | list_worlds "$filter")"
        # A first writer may have created the lock during this read.
        if [[ ! -f "$lock" ]]; then
            if [[ -n "$listing" ]]; then printf '%s\n' "$listing"; fi
            return
        fi
    fi
    exec {fd}<"$lock"
    flock -s "$fd"
    "$lister" | list_worlds "$filter"
)

valid_wrap_lane() {
    [[ "$1" =~ $LANE_MAIL_LANE_RE && "$1" != all && "$1" != noreply ]]
}

lane_exists() {
    local lane="$1" f
    [[ -d "$LANE_MAIL_ROOT/agents/$lane" ]] && return 0
    for f in "$LANES_DIR"/*; do
        # shellcheck disable=SC2154  # set by lane_mail_reg_read
        if [[ -f "$f" ]] && lane_mail_reg_read "$f" && [[ "$lm_reg_lane" == "$lane" ]]; then
            return 0
        fi
    done
    return 1
}

# Sets wrap_into and wrap_time on success. A reader may race with unwrap.
read_wrap() {
    local file="$LANE_MAIL_ROOT/agents/$1/wrapped"
    [[ -f "$file" ]] && IFS=$'\t' read -r wrap_into wrap_time 2>/dev/null < "$file" &&
        valid_wrap_lane "$wrap_into" && [[ "$wrap_time" =~ ^(0|[1-9][0-9]*)$ ]]
}

load_wraps() {
    local LC_ALL=C dir lane wrap_into wrap_time
    for dir in "$LANE_MAIL_ROOT"/agents/*; do
        lane="${dir##*/}"
        valid_wrap_lane "$lane" || continue
        read_wrap "$lane" || continue
        wrapped_lanes+=("$lane")
        link_into[$lane]="$wrap_into"
        link_time[$lane]="$wrap_time"
    done
}

# Sets resolved and caches the chain's endpoint for subsequent rows.
resolve_wrap() {
    local lane="$1" next
    local -A visited=()
    while [[ -n "${link_into[$lane]:-}" && -z "${link_end[$lane]:-}" ]]; do
        [[ -z "${visited[$lane]:-}" ]] || return 1
        visited[$lane]=1
        lane="${link_into[$lane]}"
    done
    resolved="${link_end[$lane]:-$lane}"
    for next in "${!visited[@]}"; do
        link_end[$next]="$resolved"
    done
}

# Dies unless every chain through $1 (first lane to end, using link_into)
# holds at most one recorded world: a lane with no world between two
# worlds must not bridge them.
check_chain_worlds() {
    local lane="$1" start node through first_lane first_world clash lane_world
    local -A seen=()
    for start in "${wrapped_lanes[@]}" "$lane"; do
        seen=() node="$start" through=0 first_lane="" first_world="" clash=""
        while [[ -n "$node" && -z "${seen[$node]:-}" ]]; do
            seen[$node]=1
            [[ "$node" != "$lane" ]] || through=1
            read_world "$node"
            if [[ -n "$lane_world" && -z "$first_world" ]]; then
                first_lane="$node" first_world="$lane_world"
            elif [[ -n "$lane_world" && "$lane_world" != "$first_world" && -z "$clash" ]]; then
                clash="@$first_lane ($first_world) and @$node ($lane_world)"
            fi
            node="${link_into[$node]:-}"
        done
        if (( through )) && [[ -n "$clash" ]]; then
            die "cannot wrap @$lane into @${link_into[$lane]}: the chain from @$start would join $clash, different worlds"
        fi
    done
}

wrap_lane() (
    local lane="$1" into="$2" dir="$LANE_MAIL_ROOT/agents/$1" old_world old_into resolved tmp
    local -a wrapped_lanes=()
    local -A link_into=() link_time=() link_end=()
    lock_lane_metadata || return
    lane_exists "$lane" || die "@$lane is not a lane on this host"
    lane_exists "$into" || die "@$into is not a lane on this host"
    read_world "$lane"
    old_world="$lane_world"
    read_world "$into"
    if [[ -n "$old_world" && -n "$lane_world" && "$old_world" != "$lane_world" ]]; then
        die "cannot wrap @$lane ($old_world) into @$into ($lane_world): different worlds"
    fi
    load_wraps
    old_into="${link_into[$lane]:-}"
    if [[ "$old_into" == "$into" ]]; then return 0; fi
    link_into[$lane]="$into"
    resolve_wrap "$lane" || die "wrapping @$lane into @$into would create a cycle"
    check_chain_worlds "$lane"
    mkdir -p -- "$dir"
    tmp="$(mktemp "$dir/.wrapped.XXXXXX")"
    trap 'rm -f -- "$tmp"' EXIT
    printf '%s\t%(%s)T\n' "$into" -1 > "$tmp"
    mv -f -- "$tmp" "$dir/wrapped"
    if [[ -n "$old_into" ]]; then
        printf 'lane-mail: @%s wrap changed: @%s -> @%s\n' "$lane" "$old_into" "$into" >&2
    fi
)

# Prints one refusal line and returns 1 when lane $1 has a wrap record,
# naming its immediate major and the end of its chain; $2 is the verb's
# advice ("register", "point it at") placed before the resolved lane.
# Returns 0 when the lane is not wrapped; refuses (returns 1) when a
# record exists but cannot be read. Reads only: a writer acting on the
# answer holds the metadata lock across this check and its write, since
# wrap_lane takes that lock too.
refuse_wrapped() {
    local lane="$1" advice="$2" wrap_into wrap_time resolved
    local -a wrapped_lanes=()
    local -A link_into=() link_time=() link_end=()
    if ! read_wrap "$lane"; then
        # Absent is not wrapped; a record that exists but cannot be read
        # or parsed might be a wrap, so refuse rather than guess.
        [[ -e "$LANE_MAIL_ROOT/agents/$lane/wrapped" || -L "$LANE_MAIL_ROOT/agents/$lane/wrapped" ]] || return 0
        echo "lane-mail: cannot read @$lane's wrap record ($LANE_MAIL_ROOT/agents/$lane/wrapped), so cannot tell whether it was wrapped; fix or remove it ('lane-mail.sh unwrap $lane') first" >&2
        return 1
    fi
    load_wraps
    # A record that vanished between the two reads still names its major.
    link_into[$lane]="${link_into[$lane]:-$wrap_into}"
    resolve_wrap "$lane" || {
        echo "lane-mail: @$lane was wrapped into @$wrap_into, and the wrapped records contain a cycle; run 'lane-mail.sh unwrap $lane' first" >&2
        return 1
    }
    printf "lane-mail: @%s was wrapped into @%s (%(%Y-%m-%d %H:%M)T); %s %s instead, or run 'lane-mail.sh unwrap %s' first\n" \
        "$lane" "$wrap_into" "$wrap_time" "$advice" "$resolved" "$lane" >&2
    return 1
}

# Sets (or, with an empty $2, clears) the world of existing local lane $1
# under the metadata lock. See `set-world` in the header.
set_world_verb() (
    local lane="$1" world="$2" lane_world
    lock_lane_metadata || return
    lane_exists "$lane" || die "@$lane is not a lane on this host"
    if [[ -n "$world" ]]; then
        set_world "$lane" "$world"
        return
    fi
    # Existence, not the value read: an unreadable file still holds a world.
    [[ -e "$LANE_MAIL_ROOT/agents/$lane/world" || -L "$LANE_MAIL_ROOT/agents/$lane/world" ]] || return 0
    read_world "$lane" 2>/dev/null
    rm -f -- "$LANE_MAIL_ROOT/agents/$lane/world" || die "could not clear @$lane's world"
    printf 'lane-mail: @%s world changed: %s -> (none)\n' "$lane" "${lane_world:-(unreadable)}" >&2
)

unwrap_lane() (
    [[ -d "$LANE_MAIL_ROOT" ]] || return 0
    lock_lane_metadata || return
    rm -f -- "$LANE_MAIL_ROOT/agents/$1/wrapped"
)

show_lineage() (
    local json="$1" lane resolved when world separator=""
    local -a wrapped_lanes=()
    local -A link_into=() link_time=() link_end=()
    # A shared lock keeps a poll from mixing links from successive edits.
    if [[ -f "$LANE_MAIL_ROOT/.lane-metadata.lock" ]]; then
        exec {fd}<"$LANE_MAIL_ROOT/.lane-metadata.lock"
        flock -s "$fd"
    fi
    load_wraps
    if (( json )); then printf '['; fi
    for lane in "${wrapped_lanes[@]}"; do
        resolve_wrap "$lane" || die "wrapped records contain a cycle at @$lane"
        if (( json )); then
            TZ=UTC printf -v when '%(%Y-%m-%dT%H:%M:%SZ)T' "${link_time[$lane]}"
            read_world "$lane"
            world=null
            # All interpolated names use the lane or world alphabet.
            if validate_world "$lane_world" 2>/dev/null; then world="\"$lane_world\""; fi
            printf '%s{"lane":"%s","into":"%s","resolved":"%s","wrapped_at":"%s","world":%s}' \
                "$separator" "$lane" "${link_into[$lane]}" "$resolved" "$when" "$world"
            separator=,
        else
            printf '%s\t%s\t%(%Y-%m-%d %H:%M)T\t%s\n' \
                "$lane" "${link_into[$lane]}" "${link_time[$lane]}" "$resolved"
        fi
    done
    if (( json )); then printf ']\n'; fi
)

# Sets the array `remote_hosts` to the distinct hosts, other than this one,
# named by the recipients of a `send`/`reply` invocation (args: verb, then the
# store's arguments). A reply with no --to inherits the parent's From/To/Cc.
# Also sets `recip_addrs` (every recipient, trimmed), `recip_from` (the
# --from value), `recip_self` (this host's peer name, or empty),
# `recip_all` (1 when --to or --cc names @all) and `recip_all_host` (an
# `@all:<host>` given in --to or --cc, or empty). An @all inherited by
# reply-all is dropped, as the store drops it. wrap_addrs excludes the
# sender when inherited by reply-all. recip_emit and recip_help mark
# invocations that can succeed without delivering.
find_remote_hosts() {
    local verb="$1"; shift
    local -a recips=() parts=()
    local reply_to="" have_to=0 line name self="" addr host seen h p i explicit_count from
    remote_hosts=() recip_addrs=() recip_from="" recip_all=0 recip_all_host=""
    wrap_addrs=() recip_emit=0 recip_help=0
    while (( $# )); do
        case "$1" in
            --to|--cc)
                [[ "$1" == --to ]] && have_to=1
                IFS=',' read -ra parts <<<"${2:-}"
                recips+=("${parts[@]:-}")
                for p in "${parts[@]:-}"; do
                    p="${p//[[:space:]]/}"
                    [[ "$p" == "$BROADCAST" ]] && recip_all=1
                    [[ "$p" == "$BROADCAST":* && -z "$recip_all_host" ]] && recip_all_host="$p"
                done
                shift $(( $# >= 2 ? 2 : 1 ))
                ;;
            --reply-to) reply_to="${2:-}"; shift $(( $# >= 2 ? 2 : 1 )) ;;
            --from) recip_from="${2:-}"; shift $(( $# >= 2 ? 2 : 1 )) ;;
            --emit) recip_emit=1; shift ;;
            -h|--help) recip_help=1; return 0 ;;
            --subject|--body|--attach|--hops|--header|--budget|--allow-namespace|--reach-probe|--host-alias|--seat-resources|\
            --context-ro|--context-secret|--review-target|--upstream-head|--upstream-state|--services-env)
                shift $(( $# >= 2 ? 2 : 1 ))
                ;;
            *) shift ;;
        esac
    done
    explicit_count="${#recips[@]}"
    if [[ "$verb" == reply && "$have_to" == 0 && -n "$reply_to" ]]; then
        while IFS= read -r line; do
            [[ -z "$line" ]] && break
            name="${line%%:*}"
            case "$name" in
                From|To|Cc)
                    IFS=',' read -ra parts <<<"${line#"$name":}"
                    for p in "${parts[@]:-}"; do
                        h="${p//[[:space:]]/}"
                        [[ "$h" == "$BROADCAST" || "$h" == "$BROADCAST":* ]] || recips+=("$p")
                    done
                    ;;
            esac
        done < <(FORK_SANDBOX_MAIL_ROOT="$LANE_MAIL_ROOT" "$mail_bin" show "$reply_to" 2>/dev/null || true)
    fi
    self="$(lane_mail_self_name || true)"
    recip_self="$self"
    from="$recip_from"
    if [[ -n "$self" && "$from" == *:"$self" ]]; then from="${from%%:*}"; fi
    for i in "${!recips[@]}"; do
        addr="${recips[i]}"
        addr="${addr#"${addr%%[![:space:]]*}"}"
        addr="${addr%"${addr##*[![:space:]]}"}"
        [[ -n "$addr" ]] || continue
        recip_addrs+=("$addr")
        if (( i < explicit_count )) || [[ "$addr" != "$from" ]]; then wrap_addrs+=("$addr"); fi
        [[ "$addr" == @*:* && "$addr" != "$BROADCAST":* ]] || continue
        host="${addr#*:}"
        [[ "$host" == "$self" ]] && continue
        seen=0
        for h in "${remote_hosts[@]:-}"; do [[ "$h" == "$host" ]] && seen=1; done
        (( seen )) || remote_hosts+=("$host")
    done
}

warn_wrapped_recipients() {
    local broadcast="$1" addr lane wrap_into wrap_time
    local -a expanded=()
    local -A checked=()
    # Like the inbox, only expand a broadcast whose sender is local.
    if [[ "$recip_from" != *:* || "${recip_from#*:}" == "$recip_self" ]]; then
        IFS=',' read -ra expanded <<< "$broadcast"
    fi
    for addr in "${wrap_addrs[@]}" "${expanded[@]}"; do
        addr="${addr# }"
        [[ "$addr" == @* ]] || continue
        lane="${addr#@}"
        if [[ "$lane" == *:* ]]; then
            [[ -n "$recip_self" && "${lane#*:}" == "$recip_self" ]] || continue
            lane="${lane%%:*}"
        fi
        valid_wrap_lane "$lane" && [[ -z "${checked[$lane]:-}" ]] || continue
        checked[$lane]=1
        read_wrap "$lane" || continue
        printf 'lane-mail: @%s was wrapped into @%s (%(%Y-%m-%d %H:%M)T); delivered to @%s\n' \
            "$lane" "$wrap_into" "$wrap_time" "$lane" >&2 || true
    done
}

# Sets the array `stale_warnings` to one line per local lane among the
# recipients last parsed by find_remote_hosts that has registrations but no
# live one (see "Session registrations" in lane-mail-lib.sh). A lane that was
# never registered (mailbox-only), a remote `@lane:host`, @noreply and the
# sender's own lane are never checked. Nothing here refuses or holds mail.
find_stale_lanes() {
    local addr lane f any live best t from_lane
    local -A checked=()
    stale_warnings=()
    [[ -d "$LANES_DIR" ]] || return 0
    from_lane="${recip_from#@}"
    from_lane="${from_lane%%:*}"
    for addr in "${recip_addrs[@]:-}"; do
        [[ "$addr" == @* ]] || continue
        lane="${addr#@}"
        if [[ "$lane" == *:* ]]; then
            [[ -n "$recip_self" && "${lane#*:}" == "$recip_self" ]] || continue
            lane="${lane%%:*}"
        fi
        [[ "$lane" =~ $LANE_MAIL_LANE_RE && "$lane" != noreply && "$lane" != "$from_lane" ]] || continue
        [[ -z "${checked[$lane]:-}" ]] || continue
        checked[$lane]=1
        any=0 live=0 best=0
        for f in "$LANES_DIR"/*; do
            # shellcheck disable=SC2154  # set by lane_mail_reg_read (lane-mail-lib.sh)
            [[ -f "$f" ]] && lane_mail_reg_read "$f" && [[ "$lm_reg_lane" == "$lane" ]] || continue
            any=1
            if lane_mail_reg_live; then live=1; break; fi
            t="$(lane_mail_mtime "$f")" || continue
            (( t > best )) && best=$t
        done
        (( any && ! live )) || continue
        if (( best > 0 )); then t="$(lane_mail_when "$best" age)"; else t="unknown"; fi
        stale_warnings+=("lane-mail: @$lane: registered but no live session (last seen $t); mail will wait")
    done
}

# Prints the `@all` expansion for the recipients last parsed by
# find_remote_hosts, ", "-joined: every lane `lanes` lists as live, stale or
# mailbox, except @noreply, @all and the sender's own lane. Empty when there
# is none.
broadcast_lanes() {
    local lister listing src lane from_lane out=""
    lister="$script_dir/../mods/lane-complete/bin/list-lanes.sh"
    [[ -x "$lister" ]] || die "@all: $lister not found, so the lanes cannot be listed; nothing was sent"
    listing="$("$lister")" || die "@all: listing the lanes failed; nothing was sent"
    from_lane="${recip_from#@}"
    from_lane="${from_lane%%:*}"
    while IFS=$'\t' read -r src lane _; do
        case "$src" in live|stale|mailbox) ;; *) continue ;; esac
        [[ "$lane" =~ $LANE_MAIL_LANE_RE && "$lane" != noreply && "@$lane" != "$BROADCAST" && "$lane" != "$from_lane" ]] || continue
        out="${out:+$out, }@$lane"
    done <<<"$listing"
    printf '%s' "$out"
}

# Prints one header's value from a message file ($1), or nothing.
msg_header() {
    local file="$1" name="$2" line
    while IFS= read -r line; do
        [[ -z "$line" ]] && break
        if [[ "$line" == "$name:"* ]]; then
            printf '%s' "${line#"$name": }"
            return 0
        fi
    done < "$file"
    return 0
}

# Delivers a send/reply to other hosts, then stores it here. Args: verb, then
# the store's arguments. See the header ("Other hosts") for the contract.
cross_host() {
    local verb="$1"; shift
    local self
    self="$(lane_mail_self_name)" || die "cannot determine this host's peer name; set LANE_MAIL_PEER_NAME in $(lane_mail_config_dir)/lane-mail.env (lowercase alphanumeric, '-' and '.')"

    mkdir -p -- "$LANE_MAIL_ROOT"
    work="$(mktemp -d "$LANE_MAIL_ROOT/.xhost.XXXXXX")"
    trap 'rm -rf -- "$work"' EXIT

    # A body from stdin is read once, up front: it is needed again for the
    # local copy only through the message, but the store must see a file.
    local -a args=()
    while (( $# )); do
        if [[ "$1" == --body && "${2:-}" == - ]]; then
            cat > "$work/body"
            args+=(--body "$work/body")
            shift 2
        else
            args+=("$1")
            shift
        fi
    done

    local msg="$work/msg" rc=0
    "$mail_bin" "$verb" --emit "${args[@]}" > "$msg" || rc=$?
    (( rc == 0 )) || exit "$rc"
    local is_bundle=0
    [[ "$(head -n1 -- "$msg")" == "LANE-MAIL-BUNDLE 1" ]] && is_bundle=1

    local mid from from_host
    mid="$(msg_header "$msg" Message-ID)"
    from="$(msg_header "$msg" From)"
    from_host="${from#*:}"
    [[ "$from_host" == "$self" ]] || die "--from must be a lane on this host ('$from' names host '$from_host', this host is '$self')"

    find_remote_hosts "$verb" --to "$(msg_header "$msg" To)" --cc "$(msg_header "$msg" Cc)"
    local host dest peers_file
    peers_file="$(lane_mail_peers_file)"
    local -a dests=()
    for host in "${remote_hosts[@]:-}"; do
        [[ -n "$host" ]] || continue
        dest="$(lane_mail_peer_dest "$host" || true)"
        if [[ -z "$dest" ]]; then
            die "unknown host '$host': no such peer in $peers_file (add a line '$host <ssh destination>'); nothing was sent or stored"
        fi
        dests+=("$dest")
    done

    local -a ssh_cmd
    local ssh_value timeout
    ssh_value="$(lane_mail_env_value LANE_MAIL_SSH || true)"
    read -ra ssh_cmd <<<"${ssh_value:-ssh}"
    timeout="$(lane_mail_env_value LANE_MAIL_SSH_TIMEOUT || true)"
    [[ "$timeout" =~ ^[0-9]+$ ]] && (( timeout > 0 )) || timeout=10

    local i resp delivered=""
    for i in "${!dests[@]}"; do
        host="${remote_hosts[$i]}"
        rc=0
        resp="$("${ssh_cmd[@]}" -o BatchMode=yes -o ConnectTimeout="$timeout" \
            -o ServerAliveInterval=10 -o ServerAliveCountMax=3 \
            "${dests[$i]}" lane-mail-serve deliver < "$msg" 2>"$work/err")" || rc=$?
        if (( rc != 0 )) || [[ "$resp" != "ok $mid" ]]; then
            local why
            why="$(tr '\n' ' ' < "$work/err")"
            [[ -n "$why" ]] || why="unexpected reply '${resp:0:80}'"
            # An old ingest refuses a bundle one of two ways, depending on
            # size: it checks the raw byte count before it ever parses
            # headers, so a bundle over the 1 MiB plain-message cap (the
            # common case once an attachment is involved) gets the generic
            # "over the byte cap" refusal; a bundle at or under that size
            # reaches header parsing, where the unparseable marker line
            # gets "malformed header line". Either way it is this host's
            # own old age, not a problem with the bundle, so both map to
            # the same upgrade-needed error.
            if (( is_bundle )) && { [[ "$why" == *"malformed header line"* ]] || [[ "$why" == *"message is over the "*" byte cap."* ]]; }; then
                die "delivery to '$host' failed: the far host's fork-sandbox predates attachment support and must be upgraded; nothing was stored locally${delivered:+; already delivered to:$delivered}"
            fi
            die "delivery to '$host' failed (exit $rc): ${why% }; nothing was stored locally${delivered:+; already delivered to:$delivered}"
        fi
        delivered+=" $host"
    done

    export FORK_SANDBOX_MAIL_ROOT="$LANE_MAIL_ROOT"
    if ! "$mail_bin" ingest < "$msg" >/dev/null; then
        die "delivered to$delivered but the local store write failed; $mid exists only on the remote side"
    fi
    echo "lane-mail: delivered $mid to$delivered and stored it here" >&2
    printf '%s\n' "$mid"
}

# Sets (or, with empty text, clears) the description of local lane $1 to $2.
# Refuses anything that is not one line of at most 200 characters.
set_description() {
    local lane="${1#@}" text="$2" dir tmp
    if [[ ! "$lane" =~ $LANE_MAIL_LANE_RE ]]; then
        echo "lane-mail: bad lane name '$lane' (want $LANE_MAIL_LANE_RE; only local lanes have a description)" >&2
        return 2
    fi
    if [[ "$text" == *$'\n'* || "$text" == *$'\t'* ]]; then
        echo "lane-mail: a description is one line: no newline or tab" >&2
        return 2
    fi
    if (( ${#text} > 200 )); then
        echo "lane-mail: a description is at most 200 characters (got ${#text})" >&2
        return 2
    fi
    dir="$LANE_MAIL_ROOT/agents/$lane"
    if [[ -z "$text" ]]; then
        rm -f -- "$dir/about"
        echo "lane-mail: cleared the description of @$lane"
        return 0
    fi
    mkdir -p -- "$dir"
    tmp="$(mktemp "$dir/.about.XXXXXX")"
    printf '%s\n' "$text" > "$tmp"
    mv -f -- "$tmp" "$dir/about"
    echo "lane-mail: @$lane described: $text"
}

# Reads a description from stdin ("-") into `desc_text`, trailing newlines
# dropped. Returns 2 on a NUL byte (an argument can never carry one).
read_description_stdin() {
    local bytes clean
    mkdir -p -- "$LANE_MAIL_ROOT"
    desc_tmp="$(mktemp "$LANE_MAIL_ROOT/.about-stdin.XXXXXX")"
    trap 'rm -f -- "$desc_tmp"' EXIT
    trap 'exit 130' INT TERM
    cat > "$desc_tmp"
    bytes="$(wc -c < "$desc_tmp")"
    clean="$(tr -d '\0' < "$desc_tmp" | wc -c)"
    if (( bytes != clean )); then
        echo "lane-mail: a description is one line: no NUL" >&2
        return 2
    fi
    desc_text="$(cat -- "$desc_tmp")"   # drops trailing newlines
}

# Drops one trailing slash from a directory key ("/a/b/" -> "/a/b"; the root
# "/" is left alone). Does not resolve symlinks: the key must match what the
# caller later looks up with, not what the path resolves to.
normalize_lane_dir() {
    local d="$1"
    if [[ "$d" == / ]]; then
        printf '%s' "$d"
    else
        printf '%s' "${d%/}"
    fi
}

# Sets lanes.json's entry for directory $1 to lane $2, under an exclusive
# lock: read the object, set the one key, write a temp file in the same
# directory, rename it into place, release. A missing file or parent
# directory is created. A file that exists but is not a JSON object is left
# untouched; its path is named on stderr and this returns non-zero.
lanes_json_set() (
    local dir lane lanes_dir lock_fd tmp rc=0
    dir="$(normalize_lane_dir "$1")"
    lane="$2"
    lanes_dir="$(dirname -- "$LANES_JSON")"
    mkdir -p -- "$lanes_dir"
    exec {lock_fd}>"$LANES_JSON.lock"
    if ! flock -x "$lock_fd"; then
        echo "lane-mail: could not lock $LANES_JSON.lock" >&2
        return 1
    fi
    tmp="$(mktemp "$lanes_dir/.lanes.json.XXXXXX")"
    python3 - "$LANES_JSON" "$dir" "$lane" "$tmp" <<'PY' || rc=$?
import json
import sys

path, dirkey, lane, tmp = sys.argv[1:5]
try:
    with open(path) as f:
        text = f.read()
except FileNotFoundError:
    text = ""

data = {}
if text.strip():
    try:
        data = json.loads(text)
    except ValueError:
        sys.stderr.write("lane-mail: %s is not valid JSON; left untouched\n" % path)
        sys.exit(1)
    if not isinstance(data, dict):
        sys.stderr.write("lane-mail: %s is not a JSON object; left untouched\n" % path)
        sys.exit(1)

data[dirkey] = lane
with open(tmp, "w") as f:
    json.dump(data, f)
PY
    if (( rc != 0 )); then
        rm -f -- "$tmp"
        return "$rc"
    fi
    if ! mv -f -- "$tmp" "$LANES_JSON"; then
        rm -f -- "$tmp"
        return 1
    fi
)

# Prints the lane recorded for directory $1 and exits 0; exits 1 printing
# nothing when the file or the key is missing. Takes no lock: the rename in
# lanes_json_set already rules out a torn read.
lanes_json_get() {
    local dir
    dir="$(normalize_lane_dir "$1")"
    [[ -f "$LANES_JSON" ]] || return 1
    python3 - "$LANES_JSON" "$dir" <<'PY'
import json
import sys

path, dirkey = sys.argv[1:3]
with open(path) as f:
    text = f.read()

data = {}
if text.strip():
    try:
        data = json.loads(text)
    except ValueError:
        sys.stderr.write("lane-mail: %s is not valid JSON\n" % path)
        sys.exit(2)
    if not isinstance(data, dict):
        sys.stderr.write("lane-mail: %s is not a JSON object\n" % path)
        sys.exit(2)

lane = data.get(dirkey)
if lane is None:
    sys.exit(1)
print(lane)
PY
}

cmd="${1:-}"
case "$cmd" in
    describe)
        (( $# == 3 )) || { echo 'Usage: lane-mail.sh describe <lane> "<text>"' >&2; exit 2; }
        text="$3"
        if [[ "$text" == - ]]; then
            read_description_stdin || exit 2
            text="$desc_text"
        fi
        set_description "$2" "$text"
        ;;
    register)
        lane="" about="" have_about=0 dir="" have_dir=0 world="" have_world=0
        shift
        while (( $# )); do
            case "$1" in
                --about)
                    (( $# >= 2 )) || { echo "lane-mail: --about needs a value" >&2; exit 2; }
                    about="$2"; have_about=1; shift 2 ;;
                --dir)
                    (( $# >= 2 )) || { echo "lane-mail: --dir needs a value" >&2; exit 2; }
                    dir="$2"; have_dir=1; shift 2 ;;
                --world)
                    (( $# >= 2 )) || { echo "lane-mail: --world needs a value" >&2; exit 2; }
                    validate_world "$2" || exit $?
                    world="$2"; have_world=1; shift 2 ;;
                *)
                    [[ -z "$lane" ]] || { echo 'Usage: lane-mail.sh register <lane> [--about "<text>"] [--dir <abs-path>] [--world <w>]' >&2; exit 2; }
                    lane="$1"; shift ;;
            esac
        done
        [[ -n "$lane" ]] || { echo 'Usage: lane-mail.sh register <lane> [--about "<text>"] [--dir <abs-path>] [--world <w>]' >&2; exit 2; }
        # @all is the broadcast address; no one mailbox may answer to it.
        if [[ "$lane" == all || "$lane" == "$BROADCAST" ]]; then
            echo "lane-mail: 'all' is reserved for broadcast (send --to @all) and cannot be registered" >&2
            exit 2
        fi
        if [[ ! "$lane" =~ ^[a-z0-9][a-z0-9-]*$ ]]; then
            echo "lane-mail: bad lane name '$lane' (want ^[a-z0-9][a-z0-9-]*$, no leading @)" >&2
            exit 2
        fi
        # @noreply is the store's one-way sender sentinel (`send` without
        # --from); a mailbox answering to it would turn "no return address"
        # into a real one.
        if [[ "$lane" == noreply ]]; then
            echo "lane-mail: 'noreply' is reserved for one-way mail (send without --from) and cannot be registered" >&2
            exit 2
        fi
        # Validate --dir before anything is written, same as --about below.
        if (( have_dir )) && [[ "$dir" != /* ]]; then
            echo "lane-mail: --dir must be an absolute path (got '$dir')" >&2
            exit 2
        fi
        # A retired name being claimed is almost always a stale lookup;
        # the session should learn the new name (see the header).
        refuse_wrapped "$lane" register || exit 2
        sid="$(lane_mail_session_id)"
        if [[ -z "$sid" ]]; then
            echo "lane-mail: neither CLAUDE_CODE_SESSION_ID nor ANTIGRAVITY_CONVERSATION_ID is set; run from inside a Claude Code or agy session" >&2
            exit 1
        fi
        # Validate the description before registering, so a refusal changes nothing.
        if (( have_about )) && [[ "$about" == - ]]; then
            read_description_stdin || exit 2
            about="$desc_text"
        fi
        if (( have_about )); then
            if [[ "$about" == *$'\n'* || "$about" == *$'\t'* ]] || (( ${#about} > 200 )); then
                set_description "$lane" "$about" || exit 2
            fi
        fi
        if (( ! have_world )) && [[ -n "${LANE_MAIL_WORLD_CMD:-}" ]]; then world_from_command; fi
        # First of the writes: a malformed lanes.json refuses before the
        # session is registered, so the refusal changes nothing.
        # Held from here to exit: a wrap (which takes the same lock) cannot
        # land between the final wrapped check and the writes it permits.
        lock_lane_metadata || exit $?
        refuse_wrapped "$lane" register || exit 2
        if (( have_dir )); then lanes_json_set "$dir" "$lane" || exit $?; fi
        mkdir -p "$LANES_DIR"
        lane_mail_reg_write "$LANES_DIR/$sid" "$lane" || die "could not write $LANES_DIR/$sid"
        echo "lane-mail: session ${sid:0:8}... registered as @$lane"
        if (( have_about )); then set_description "$lane" "$about"; fi
        if [[ -n "$world" ]]; then set_world "$lane" "$world"; fi
        # Registering arms no watch. Say how, here, where the caller acts.
        echo "lane-mail: to be woken when mail lands, run 'lane-mail-watch.sh $lane --wait'"
        echo "lane-mail: as a background command (not a Monitor, which expires); mark"
        echo "lane-mail: handled mail seen before relaunching it."
        ;;
    lane-for)
        (( $# == 2 )) || { echo 'Usage: lane-mail.sh lane-for <abs-path>' >&2; exit 2; }
        lanes_json_get "$2"
        ;;
    set-lane-for)
        (( $# == 3 )) || { echo 'Usage: lane-mail.sh set-lane-for <abs-path> <lane>' >&2; exit 2; }
        dir="$2" lane="${3#@}"
        if [[ "$dir" != /* ]]; then
            echo "lane-mail: set-lane-for needs an absolute path (got '$dir')" >&2
            exit 2
        fi
        if [[ ! "$lane" =~ $LANE_MAIL_LANE_RE ]]; then
            echo "lane-mail: bad lane name '$3' (want $LANE_MAIL_LANE_RE; only a local lane)" >&2
            exit 2
        fi
        if [[ "$lane" == all || "$lane" == noreply ]]; then
            echo "lane-mail: '$lane' is reserved and cannot be a directory's lane" >&2
            exit 2
        fi
        # Checked again under the metadata lock, held through the write,
        # so a concurrent wrap cannot slip in between.
        refuse_wrapped "$lane" "point it at" || exit 2
        lock_lane_metadata || exit $?
        refuse_wrapped "$lane" "point it at" || exit 2
        lanes_json_set "$dir" "$lane" || exit $?
        ;;
    set-world)
        (( $# == 3 )) || { echo 'Usage: lane-mail.sh set-world <lane> <world>   ("" clears)' >&2; exit 2; }
        lane="${2#@}"
        if ! valid_wrap_lane "$lane"; then
            echo "lane-mail: bad lane name '$2' (want $LANE_MAIL_LANE_RE; only a local lane, not all or noreply)" >&2
            exit 2
        fi
        if [[ -n "$3" ]]; then validate_world "$3" || exit $?; fi
        set_world_verb "$lane" "$3"
        ;;
    registration)
        sid="$(lane_mail_session_id)"
        if [[ -n "$sid" && -f "$LANES_DIR/$sid" ]] && lane_mail_reg_read "$LANES_DIR/$sid"; then
            # shellcheck disable=SC2154  # set by lane_mail_reg_read (lane-mail-lib.sh)
            printf '%s\n' "$lm_reg_lane"
        else
            echo "lane-mail: this session has no registered lane" >&2
            exit 1
        fi
        ;;
    unregister)
        # For an outgoing session that handed its lane to a successor:
        # while registered, its Stop hook demands inbox-zero and would
        # have it mark seen -- i.e. steal -- mail meant for the next
        # session. Deregistering silences the hooks; the mail waits.
        sid="$(lane_mail_session_id)"
        if [[ -n "$sid" && -f "$LANES_DIR/$sid" ]]; then
            lane_mail_reg_read "$LANES_DIR/$sid" || true
            # shellcheck disable=SC2154  # set by lane_mail_reg_read (lane-mail-lib.sh)
            lane="$lm_reg_lane"
            rm -f "$LANES_DIR/$sid"
            echo "lane-mail: session ${sid:0:8}... unregistered from @$lane"
        else
            echo "lane-mail: this session has no registered lane" >&2
            exit 1
        fi
        ;;
    wrap)
        [[ $# == 4 && "$3" == --into ]] || die 'usage: wrap <lane> --into <major>'
        lane="${2#@}" into="${4#@}"
        valid_wrap_lane "$lane" || die "invalid local lane for wrap: '$2'"
        valid_wrap_lane "$into" || die "invalid local destination for wrap: '$4'"
        [[ "$lane" != "$into" ]] || die "cannot wrap @$lane into itself"
        wrap_lane "$lane" "$into"
        ;;
    unwrap)
        (( $# == 2 )) || die 'usage: unwrap <lane>'
        lane="${2#@}"
        valid_wrap_lane "$lane" || die "invalid local lane for unwrap: '$2'"
        unwrap_lane "$lane"
        ;;
    lineage)
        if (( $# == 1 )); then
            show_lineage 0
        elif [[ $# == 2 && "$2" == --json ]]; then
            show_lineage 1
        else
            die 'usage: lineage [--json]'
        fi
        ;;
    send|reply)
        export FORK_SANDBOX_MAIL_ROOT="$LANE_MAIL_ROOT"
        remote_hosts=()
        find_remote_hosts "$cmd" "${@:2}"
        if (( recip_help )); then exec "$mail_bin" "$@"; fi
        [[ -z "$recip_all_host" ]] || die "$recip_all_host: broadcast is local-only; @all takes no host (name a remote lane as @lane:host); nothing was sent"
        args=("${@:2}")
        if [[ "$cmd" == send && -z "$recip_from" ]]; then
            sid="$(lane_mail_session_id)"
            if [[ -n "$sid" && -f "$LANES_DIR/$sid" ]] && lane_mail_reg_read "$LANES_DIR/$sid"; then
                recip_from="@$lm_reg_lane"
                args=(--from "$recip_from" "${args[@]}")
            fi
        fi
        for (( i = 0; i < ${#args[@]}; i++ )); do
            if [[ "${args[i]}" == --header && "${args[i+1]:-}" =~ ^[[:space:]]*[Xx]-[Ll][Aa][Nn][Ee]-[Bb][Rr][Oo][Aa][Dd][Cc][Aa][Ss][Tt][[:space:]]*: ]]; then
                die "--header may not set X-Lane-Broadcast; address the message to @all instead"
            fi
        done
        broadcast=""
        if (( recip_all )); then
            broadcast="$(broadcast_lanes)" || exit $?
            [[ -z "$broadcast" ]] || args+=(--header "X-Lane-Broadcast: $broadcast")
        fi
        find_stale_lanes
        rc=0
        if (( ${#remote_hosts[@]} > 0 )); then
            cross_host "$cmd" "${args[@]}"
        else
            "$mail_bin" "$cmd" "${args[@]}" || rc=$?
        fi
        # Delivered: say which local recipients have no session to read it.
        if (( rc == 0 )); then
            if (( recip_all )); then
                echo "lane-mail: @all reached ${broadcast:-no other local lane}" >&2
            fi
            for w in "${stale_warnings[@]:-}"; do [[ -z "$w" ]] || echo "$w" >&2; done
            if (( ! recip_emit )); then warn_wrapped_recipients "$broadcast"; fi
        fi
        exit "$rc"
        ;;
    show|tree|list|inbox|seen)
        export FORK_SANDBOX_MAIL_ROOT="$LANE_MAIL_ROOT"
        exec "$mail_bin" "$@"
        ;;
    kv)
        # The store sits under the fixed root like everything else written
        # here; the helper is given its directory, never the caller.
        exec python3 "$script_dir/lane-mail-kv.py" "$LANE_MAIL_ROOT/kv" "${@:2}"
        ;;
    lanes)
        # The lane-complete mod's lister already merges every source and
        # reads its paths from these scripts; one lister, two callers.
        lister="$script_dir/../mods/lane-complete/bin/list-lanes.sh"
        [[ -x "$lister" ]] || die "lanes: $lister not found (lane-mail.sh must run from a fork-sandbox checkout)"
        if (( $# == 1 )); then
            list_lanes "$lister" ""
        elif (( $# == 3 )) && [[ "$2" == --world ]]; then
            validate_world "$3" || exit $?
            list_lanes "$lister" "$3"
        else
            exec "$lister" "${@:2}"
        fi
        ;;
    -h|--help|"")
        usage
        exit 0
        ;;
    *)
        echo "lane-mail: unknown subcommand '$cmd' (see --help)" >&2
        exit 2
        ;;
esac
