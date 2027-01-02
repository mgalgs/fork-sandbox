#!/usr/bin/env bash
# lane-mail-lineage-test.sh -- Exercise wrap records, lineage and delivery
# notices with a scratch mail root and session registry.

set -uo pipefail

repo_dir="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
scratch="$(mktemp -d)"
root="$scratch/root"
reg_name="lane-mail-lineage-test-$$"
reg_dir="/tmp/claude-$(id -u)/$reg_name"
cleanup() { rm -rf -- "$scratch" "$reg_dir"; }
trap cleanup EXIT

cp -R "$repo_dir/scripts" "$scratch/scripts"
mkdir -p "$scratch/mods/lane-complete" "$scratch/config" "$reg_dir"
cp -R "$repo_dir/mods/lane-complete/bin" "$scratch/mods/lane-complete/bin"
sed -i "s|^LANE_MAIL_ROOT=.*|LANE_MAIL_ROOT=$root|" "$scratch/scripts/lane-mail-lib.sh"
sed -i "s|^LANES_DIR=.*|LANES_DIR=\"/tmp/claude-\$(id -u)/$reg_name\"|" "$scratch/scripts/lane-mail.sh"
export FORK_SANDBOX_CONFIG_DIR="$scratch/config" TZ=America/Los_Angeles
printf 'LANE_MAIL_PEER_NAME=local-host\n' > "$FORK_SANDBOX_CONFIG_DIR/lane-mail.env"
unset LANE_MAIL_WORLD_CMD

pass=0 fail=0
ok() { printf '  ok    %s\n' "$1"; pass=$(( pass + 1 )); }
no() { printf '  FAIL  %s\n' "$1"; [[ -n "${2:-}" ]] && printf '        %s\n' "$2"; fail=$(( fail + 1 )); }
check() {
    if [[ "$2" == "$3" ]]; then ok "$1"; else no "$1" "expected '$2', got '$3'"; fi
}
lm() { "$scratch/scripts/lane-mail.sh" "$@"; }
refuses() {
    local label="$1" reason="$2" error
    shift 2
    if error="$(lm "$@" 2>&1)" || [[ "$error" != *"$reason"* ]]; then
        no "$label" "$error"
    else
        ok "$label"
    fi
}
has_message() { lm inbox "$1" --all | cut -f1 | grep -Fxc -- "$2"; }
note_count() { grep -Fc "was wrapped into" "$scratch/stderr"; }

printf '== wrap and lineage ==\n'
check "an empty JSON listing is an array" '[]' "$(lm lineage --json)"
check "an empty text listing is silent" '' "$(lm lineage)"
mkdir -p "$root/agents/"{a,a-next,b,c,d,other,all,noreply}
printf 'north\n' > "$root/agents/a/world"
printf 'north\n' > "$root/agents/b/world"
printf 'south\n' > "$root/agents/other/world"
printf 'registered\n' > "$reg_dir/session"
if lm wrap @a --into @b && lm wrap b --into c && lm wrap a-next --into registered; then
    ok "wrap accepts local mailboxes, a registered-only lane, leading @ and chains"
else
    no "wrap accepts local mailboxes, a registered-only lane, leading @ and chains"
fi
record="$root/agents/a/wrapped"
if [[ "$(<"$record")" =~ ^b$'\t'[0-9]+$ ]]; then
    ok "the wrap record holds the immediate major and epoch seconds"
else
    no "the wrap record holds the immediate major and epoch seconds"
fi

refuses "self-wrap is refused" "into itself" wrap a --into a
refuses "a transitive cycle is refused" "cycle" wrap c --into a
refuses "a cross-world link is refused" "different worlds" wrap a --into other
refuses "an unknown source is refused" "not a lane" wrap missing --into a
refuses "an unknown major is refused" "not a lane" wrap a --into missing
refuses "a remote source is refused" "invalid local lane" wrap a:local-host --into c
refuses "a remote major is refused" "invalid local destination" wrap a --into c:far
refuses "an empty major is refused" "invalid local destination" wrap a --into ""
refuses "the broadcast address is refused" "invalid local lane" wrap @all --into a
refuses "the one-way address is refused" "invalid local destination" wrap a --into @noreply
refuses "unwrap refuses a remote address" "invalid local lane" unwrap a:far

# Pin times so idempotence and the two time formats can be tested without
# sleeping or depending on the clock tick when the command ran.
printf 'b\t1\n' > "$record"
printf 'registered\t2\n' > "$root/agents/a-next/wrapped"
printf 'c\t3\n' > "$root/agents/b/wrapped"
if lm wrap a --into b 2>"$scratch/stderr" &&
    [[ "$(<"$record")" == $'b\t1' && ! -s "$scratch/stderr" ]]; then
    ok "repeating the same link keeps its original timestamp and stays silent"
else
    no "repeating the same link keeps its original timestamp and stays silent"
fi
check "text lineage is name-sorted, local time, and resolves the chain" \
    $'a\tb\t1969-12-31 16:00\tc\na-next\tregistered\t1969-12-31 16:00\tregistered\nb\tc\t1969-12-31 16:00\tc' \
    "$(lm lineage)"
if lm lineage --json > "$scratch/lineage.json" &&
    python3 - "$scratch/lineage.json" <<'PY'
import json
import sys

with open(sys.argv[1]) as result:
    assert json.load(result) == [
        {"lane": "a", "into": "b", "resolved": "c", "wrapped_at": "1970-01-01T00:00:01Z", "world": "north"},
        {"lane": "a-next", "into": "registered", "resolved": "registered", "wrapped_at": "1970-01-01T00:00:02Z", "world": None},
        {"lane": "b", "into": "c", "resolved": "c", "wrapped_at": "1970-01-01T00:00:03Z", "world": "north"},
    ]
PY
then
    ok "JSON lineage has sorted rows, UTC timestamps, worlds and resolved endpoints"
else
    no "JSON lineage has sorted rows, UTC timestamps, worlds and resolved endpoints"
fi
check "wrapped lanes still appear in lanes" $'mailbox\ta\t\t\tnorth' \
    "$(lm lanes --world north | awk -F '\t' '$2 == "a"')"

if lm wrap a --into d 2>"$scratch/stderr" &&
    [[ "$(<"$record")" =~ ^d$'\t'[0-9]+$ && "$(<"$record")" != $'d\t1' &&
       "$(<"$scratch/stderr")" == *"@b -> @d"* && $(wc -l < "$scratch/stderr") == 1 ]]; then
    ok "repointing a link refreshes its time and warns once"
else
    no "repointing a link refreshes its time and warns once"
fi

printf '== delivery notices ==\n'
printf 'd\t1\n' > "$record"
printf 'message body\n' > "$scratch/body"
if id="$(lm send --from @c --to @a:local-host --cc '@a, @b' --subject lineage --body "$scratch/body" 2>"$scratch/stderr")" &&
    [[ "$(note_count)" == 2 ]] &&
    grep -Fxq 'lane-mail: @a was wrapped into @d (1969-12-31 16:00); delivered to @a' "$scratch/stderr" &&
    grep -Fxq 'lane-mail: @b was wrapped into @c (1969-12-31 16:00); delivered to @b' "$scratch/stderr"; then
    ok "send reports each wrapped lane once, including a host-qualified local lane"
else
    no "send reports each wrapped lane once, including a host-qualified local lane" "$(<"$scratch/stderr")"
fi
check "send is delivered to the addressed lane and not its major" '1 0' \
    "$(has_message a "$id") $(has_message d "$id")"

if reply="$(lm reply --from @a --reply-to "$id" --body "$scratch/body" 2>"$scratch/stderr")" &&
    [[ "$(note_count)" == 1 ]] &&
    grep -Fxq 'lane-mail: @b was wrapped into @c (1969-12-31 16:00); delivered to @b' "$scratch/stderr" &&
    [[ "$(has_message b "$reply")" == 1 ]]; then
    ok "reply-all warns for the inherited recipient, leaving out the replying lane"
else
    no "reply-all warns for the inherited recipient, leaving out the replying lane" "$(<"$scratch/stderr")"
fi

if lm send --from @c:local-host --to @all --subject broadcast --body "$scratch/body" > /dev/null 2>"$scratch/stderr" &&
    [[ "$(note_count)" == 3 ]]; then
    ok "broadcast warns for its wrapped recipients"
else
    no "broadcast warns for its wrapped recipients" "$(<"$scratch/stderr")"
fi
if foreign="$(lm send --from @other:far --to @all --cc @b --subject broadcast --body "$scratch/body" 2>"$scratch/stderr")" &&
    [[ "$(note_count)" == 1 && "$(has_message a "$foreign")" == 0 && "$(has_message b "$foreign")" == 1 ]] &&
    grep -Fq '@b was wrapped into' "$scratch/stderr"; then
    ok "a foreign broadcast warns only for its explicitly addressed wrapped lane"
else
    no "a foreign broadcast warns only for its explicitly addressed wrapped lane" "$(<"$scratch/stderr")"
fi
for verb in send reply; do
    if lm "$verb" --to @a --help > /dev/null 2>"$scratch/stderr" && [[ "$(note_count)" == 0 ]]; then
        ok "$verb help has no wrapped notice"
    else
        no "$verb help has no wrapped notice" "$(<"$scratch/stderr")"
    fi
done
if lm reply --from @c --to @a --reply-to missing --body "$scratch/body" > /dev/null 2>"$scratch/stderr" ||
    [[ "$(note_count)" != 0 ]]; then
    no "a failed delivery has no wrapped notice" "$(<"$scratch/stderr")"
else
    ok "a failed delivery has no wrapped notice"
fi

if lm unwrap @a && lm unwrap a > "$scratch/stdout" 2>"$scratch/stderr" &&
    [[ ! -e "$record" && ! -s "$scratch/stdout" && ! -s "$scratch/stderr" ]] &&
    lm unwrap b && lm unwrap a-next; then
    ok "unwrap removes the record and succeeds silently when repeated"
else
    no "unwrap removes the record and succeeds silently when repeated"
fi
check "removing all links restores the empty JSON array" '[]' "$(lm lineage --json)"

printf '== worlds along a chain ==\n'
mkdir -p "$root/agents/"{x,m,y,p,q,r,s,t}
printf 'north\n' > "$root/agents/x/world"
printf 'south\n' > "$root/agents/y/world"
if lm wrap x --into m; then ok "a lane may wrap into a lane with no world"; else no "a lane may wrap into a lane with no world"; fi
refuses "extending a chain into another world is refused" "the chain from @x" wrap m --into y
lm unwrap x
if lm wrap m --into y; then ok "a worldless lane may wrap into a world"; else no "a worldless lane may wrap into a world"; fi
refuses "joining a chain that ends in another world is refused" "different worlds" wrap x --into m
printf 'north\n' > "$root/agents/p/world"
printf 'south\n' > "$root/agents/r/world"
printf 'q\t1\n' > "$root/agents/p/wrapped"
printf 'r\t1\n' > "$root/agents/q/wrapped"
if lm wrap s --into t; then
    ok "a mixed chain recorded earlier does not block an unrelated wrap"
else
    no "a mixed chain recorded earlier does not block an unrelated wrap"
fi

printf '== registering a wrapped lane ==\n'
mkdir -p "$root/agents/"{old,mid,new}
printf 'kept\n' > "$root/agents/old/about"
printf 'mid\t1\n' > "$root/agents/old/wrapped"
printf 'new\t1\n' > "$root/agents/mid/wrapped"
export HOME="$scratch/home"
lanes_json="$HOME/.local/state/fork-sandbox/lanes.json"
mkdir -p "${lanes_json%/*}"
printf '{"/proj/old": "old"}' > "$lanes_json"
cp -- "$lanes_json" "$scratch/lanes.bak"
reg() { CLAUDE_CODE_SESSION_ID=wrapped-session "$scratch/scripts/lane-mail.sh" register "$@"; }
unchanged() {
    [[ ! -e "$reg_dir/wrapped-session" && "$(<"$root/agents/old/about")" == kept &&
       ! -e "$root/agents/old/world" ]] && cmp -s -- "$lanes_json" "$scratch/lanes.bak"
}
want="lane-mail: @old was wrapped into @mid (1969-12-31 16:00); register new instead, or run 'lane-mail.sh unwrap old' first"
if error="$(reg old --dir /proj/x --about changed --world north 2>&1)"; then
    no "register refuses a wrapped lane" "$error"
elif [[ "$error" == "$want" ]] && unchanged; then
    ok "register refuses a wrapped lane, naming its major and the chain's end, writing nothing"
else
    no "register refuses a wrapped lane, naming its major and the chain's end, writing nothing" "$error"
fi
if error="$(reg mid 2>&1)" || [[ "$error" != *"@mid was wrapped into @new"*"register new instead"* ]] ||
    [[ -e "$reg_dir/wrapped-session" ]]; then
    no "register refuses a lane wrapped directly into its major" "$error"
else
    ok "register refuses a lane wrapped directly into its major"
fi
if error="$(lm set-lane-for /proj/old @old 2>&1)" ||
    [[ "$error" != *"@old was wrapped into @mid"*"point it at new instead"*"unwrap old"* ]] || ! unchanged; then
    no "set-lane-for refuses a wrapped lane with lanes.json unchanged" "$error"
else
    ok "set-lane-for refuses a wrapped lane with lanes.json unchanged"
fi
# Each acceptance is paired with the refusal just before it, so it fails
# on a script that refuses nothing (or everything).
if ! lm set-lane-for /proj/old mid 2>/dev/null && unchanged &&
    lm set-lane-for /proj/old new && [[ "$(lm lane-for /proj/old)" == new ]]; then
    ok "set-lane-for refuses a mid-chain lane and accepts the resolved one"
else
    no "set-lane-for refuses a mid-chain lane and accepts the resolved one"
fi
if ! reg old >/dev/null 2>&1 && [[ ! -e "$reg_dir/wrapped-session" ]] &&
    reg new >/dev/null 2>&1 && [[ "$(<"$reg_dir/wrapped-session")" == new* ]]; then
    ok "register refuses the wrapped lane and accepts the resolved one"
else
    no "register refuses the wrapped lane and accepts the resolved one"
fi
printf 'old\t1\n' > "$root/agents/new/wrapped"
if error="$(reg mid 2>&1)" || [[ "$error" != *"cycle"* ]]; then
    no "register refuses a lane on a cyclic chain" "$error"
else
    ok "register refuses a lane on a cyclic chain"
fi
mkdir -p "$root/agents/newest"
printf 'newest\t1\n' > "$root/agents/new/wrapped"
if [[ "$(CLAUDE_CODE_SESSION_ID=wrapped-session lm registration)" == new ]] &&
    error="$(CLAUDE_CODE_SESSION_ID=other-session lm register new 2>&1)"; then
    no "wrapping a lane leaves an existing registration alone, refusing only new claims" "$error"
elif [[ "$(CLAUDE_CODE_SESSION_ID=wrapped-session lm registration)" == new &&
        "$error" == *"register newest instead"* && ! -e "$reg_dir/other-session" ]]; then
    ok "wrapping a lane leaves an existing registration alone, refusing only new claims"
else
    no "wrapping a lane leaves an existing registration alone, refusing only new claims" "$error"
fi
lm unwrap new
if ! reg old --dir /proj/old >/dev/null 2>&1 && [[ "$(lm lane-for /proj/old)" == new ]] &&
    ! lm set-lane-for /proj/other old 2>/dev/null && lm unwrap old &&
    reg old --dir /proj/old >/dev/null 2>&1 && [[ "$(lm lane-for /proj/old)" == old ]] &&
    lm set-lane-for /proj/other old && [[ "$(lm lane-for /proj/other)" == old ]]; then
    ok "register and set-lane-for refuse a wrapped lane until unwrap, then accept it"
else
    no "register and set-lane-for refuse a wrapped lane until unwrap, then accept it"
fi

printf '== a wrap racing a claim, and an unreadable wrap record ==\n'
# Hold the metadata lock, start a claim of @racer (not yet wrapped, so it
# passes any early check), wait until it blocks on the lock, wrap @racer,
# then release: the claim must see the wrap and write nothing.
mkdir -p "$root/agents/"{racer,winner}
rm -f -- "$reg_dir/race-session"
printf '{"/proj/race": "winner"}' > "$lanes_json"
cp -- "$lanes_json" "$scratch/lanes.bak"
race_claim() {
    local label="$1" lock_fd pid i error
    shift
    exec {lock_fd}>>"$root/.lane-metadata.lock"
    flock -x "$lock_fd"
    CLAUDE_CODE_SESSION_ID=race-session "$scratch/scripts/lane-mail.sh" "$@" \
        >/dev/null 2>"$scratch/race.err" {lock_fd}>&- &
    pid=$!
    for (( i = 0; i < 100; i++ )); do
        pgrep -x -P "$pid" flock >/dev/null && break
        sleep 0.05
    done
    printf 'winner\t1\n' > "$root/agents/racer/wrapped"
    exec {lock_fd}>&-
    if wait "$pid"; then
        no "$label" "the claim succeeded"
    else
        error="$(<"$scratch/race.err")"
        if [[ "$error" == *"@racer was wrapped into @winner"* && ! -e "$reg_dir/race-session" &&
              ! -e "$root/agents/racer/about" && ! -e "$root/agents/racer/world" ]] &&
            cmp -s -- "$lanes_json" "$scratch/lanes.bak"; then
            ok "$label"
        else
            no "$label" "$error"
        fi
    fi
    rm -f -- "$root/agents/racer/wrapped"
}
race_claim "register re-checks under the metadata lock, writing nothing after a racing wrap" \
    register racer --dir /proj/race --about stale --world north
race_claim "set-lane-for re-checks under the metadata lock, leaving lanes.json alone" \
    set-lane-for /proj/race racer

if (( EUID != 0 )); then
    printf 'winner\t1\n' > "$root/agents/racer/wrapped"
    chmod 000 "$root/agents/racer/wrapped"
    if ! reg racer --dir /proj/race 2>"$scratch/race.err" >/dev/null &&
        [[ "$(<"$scratch/race.err")" == *"cannot read @racer's wrap record"* ]] &&
        [[ "$(CLAUDE_CODE_SESSION_ID=wrapped-session lm registration)" == old ]] &&
        ! lm set-lane-for /proj/race racer 2>/dev/null &&
        cmp -s -- "$lanes_json" "$scratch/lanes.bak"; then
        ok "an unreadable wrap record refuses register and set-lane-for"
    else
        no "an unreadable wrap record refuses register and set-lane-for" "$(<"$scratch/race.err")"
    fi
    chmod 600 "$root/agents/racer/wrapped"
    rm -f -- "$root/agents/racer/wrapped"
fi

printf '== send without --from ==\n'
from_of() { lm show "$1" | sed -n 's/^From: //p' | head -n1; }
CLAUDE_CODE_SESSION_ID=sender-session lm register sender-lane >/dev/null 2>&1
id="$(printf 'hi\n' | CLAUDE_CODE_SESSION_ID=sender-session lm send --to @c --subject s --body - 2>/dev/null)"
check "a registered session's send without --from is from its lane" "@sender-lane" "$(from_of "$id")"
id="$(printf 'hi\n' | CLAUDE_CODE_SESSION_ID=sender-session lm send --from @noreply --to @c --subject s --body - 2>/dev/null)"
check "an explicit --from @noreply stays one-way" "@noreply" "$(from_of "$id")"
id="$(printf 'hi\n' | env -u CLAUDE_CODE_SESSION_ID -u ANTIGRAVITY_CONVERSATION_ID "$scratch/scripts/lane-mail.sh" send --to @c --subject s --body - 2>/dev/null)"
check "a send outside any session stays one-way" "@noreply" "$(from_of "$id")"
id="$(printf 'hi\n' | CLAUDE_CODE_SESSION_ID=unregistered-session lm send --to @c --subject s --body - 2>/dev/null)"
check "a send from an unregistered session stays one-way" "@noreply" "$(from_of "$id")"
rm -f -- "$reg_dir/sender-session"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
(( fail == 0 ))
