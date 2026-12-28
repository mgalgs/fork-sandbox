#!/usr/bin/env bash
# lane-mail-test.sh -- Exercise lane-mail.sh's session registration: the
# lane mapping it writes, and the hint it prints for arming a watch.
#
# Registration writes a per-session file under /tmp/claude-$UID; this uses
# an invented session id and removes the file it created.
#
# Usage: tests/lane-mail-test.sh

set -uo pipefail

repo_dir="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
lane_mail="$repo_dir/scripts/lane-mail.sh"

pass=0
fail=0
ok() { printf '  ok    %s\n' "$1"; pass=$(( pass + 1 )); }
no() { printf '  FAIL  %s\n' "$1"; [[ -n "${2:-}" ]] && printf '        %s\n' "$2"; fail=$(( fail + 1 )); }

# Reads lanes.json directly (never through lane-mail.sh), so write-path
# assertions do not depend on the lane-for lookup verb being present.
json_value() {  # json_value <file> <key>
    python3 -c '
import json, sys
path, key = sys.argv[1], sys.argv[2]
try:
    with open(path) as f:
        data = json.load(f)
except Exception:
    sys.exit(3)
if not isinstance(data, dict) or key not in data:
    sys.exit(1)
print(data[key])
' "$1" "$2"
}

sid="lane-mail-test-$$-$RANDOM"
lanes_file="/tmp/claude-$(id -u)/lane-mail-lanes/$sid"
sid2="$sid-b"
lanes_file2="/tmp/claude-$(id -u)/lane-mail-lanes/$sid2"
scratch="$(mktemp -d)"
dir_sids=()   # extra session ids used by the lanes.json tests below
dir_homes=()  # scratch $HOME dirs used by the lanes.json tests below
cleanup() {
    rm -f -- "$lanes_file" "$lanes_file2"
    rm -rf -- "$scratch"
    local s h
    for s in "${dir_sids[@]:-}"; do
        [[ -n "$s" ]] && rm -f -- "/tmp/claude-$(id -u)/lane-mail-lanes/$s"
    done
    for h in "${dir_homes[@]:-}"; do
        [[ -n "$h" ]] && rm -rf -- "$h"
    done
}
trap cleanup EXIT
unset LANE_MAIL_WORLD_CMD

printf '== register ==\n'

# CLAUDE_PID names this shell as the registering Claude Code process, so the
# registration is live for as long as the test runs, with or without a real
# Claude Code above it.
export CLAUDE_PID=$$
out="$(CLAUDE_CODE_SESSION_ID="$sid" "$lane_mail" register testlane 2>&1)"
rc=$?
if (( rc == 0 )); then ok "register succeeds"; else no "register succeeds" "rc=$rc: $out"; fi
if [[ "$out" == *"registered as @testlane"* ]]; then
    ok "register names the lane"
else
    no "register names the lane" "$out"
fi
if [[ "$out" == *"lane-mail-watch.sh testlane --wait"* ]]; then
    ok "register says how to arm a --wait watch for the lane"
else
    no "register says how to arm a --wait watch for the lane" "$out"
fi
if [[ "$out" == *"not a Monitor"* ]]; then
    ok "register steers away from a Monitor"
else
    no "register steers away from a Monitor" "$out"
fi

reg="$(CLAUDE_CODE_SESSION_ID="$sid" "$lane_mail" registration 2>&1)"
if [[ "$reg" == testlane ]]; then
    ok "registration reads the lane back"
else
    no "registration reads the lane back" "$reg"
fi

if CLAUDE_CODE_SESSION_ID="$sid" "$lane_mail" register @bad >/dev/null 2>&1; then
    no "a lane name with a leading @ is refused"
else
    ok "a lane name with a leading @ is refused"
fi

printf '== agy session id ==\n'

# agy exports ANTIGRAVITY_CONVERSATION_ID, not CLAUDE_CODE_SESSION_ID.
agy_sid="$sid-agy"
dir_sids+=("$agy_sid")
agy() { env -u CLAUDE_CODE_SESSION_ID ANTIGRAVITY_CONVERSATION_ID="$agy_sid" "$lane_mail" "$@"; }
out="$(agy register agylane 2>&1)"; rc=$?
if (( rc == 0 )) && [[ "$(head -n1 "/tmp/claude-$(id -u)/lane-mail-lanes/$agy_sid" 2>/dev/null)" == agylane ]]; then
    ok "register uses ANTIGRAVITY_CONVERSATION_ID when CLAUDE_CODE_SESSION_ID is unset"
else
    no "register uses ANTIGRAVITY_CONVERSATION_ID when CLAUDE_CODE_SESSION_ID is unset" "rc=$rc: $out"
fi
if [[ "$(agy registration 2>&1)" == agylane ]]; then
    ok "registration uses ANTIGRAVITY_CONVERSATION_ID"
else
    no "registration uses ANTIGRAVITY_CONVERSATION_ID"
fi
reg="$(CLAUDE_CODE_SESSION_ID="$sid" ANTIGRAVITY_CONVERSATION_ID="$agy_sid" "$lane_mail" registration 2>&1)"
if [[ "$reg" == testlane ]]; then
    ok "with both ids set, the Claude Code one wins"
else
    no "with both ids set, the Claude Code one wins" "$reg"
fi
out="$(agy unregister 2>&1)"; rc=$?
if (( rc == 0 )) && [[ "$out" == *"unregistered from @agylane" && ! -e "/tmp/claude-$(id -u)/lane-mail-lanes/$agy_sid" ]]; then
    ok "unregister uses ANTIGRAVITY_CONVERSATION_ID"
else
    no "unregister uses ANTIGRAVITY_CONVERSATION_ID" "rc=$rc: $out"
fi
out="$(env -u CLAUDE_CODE_SESSION_ID -u ANTIGRAVITY_CONVERSATION_ID "$lane_mail" register nolane 2>&1)"; rc=$?
if (( rc != 0 )) && [[ "$out" == *ANTIGRAVITY_CONVERSATION_ID* ]]; then
    ok "register with neither id set is refused"
else
    no "register with neither id set is refused" "rc=$rc: $out"
fi

printf '== lanes ==\n'

# The registration above is still in place, so the lister must show it.
lanes="$("$lane_mail" lanes 2>&1)"
rc=$?
if (( rc == 0 )); then ok "lanes succeeds"; else no "lanes succeeds" "rc=$rc: $lanes"; fi
if grep -q $'^live\ttestlane\t\t[0-9]' <<<"$lanes"; then
    ok "lanes lists a registered lane as live"
else
    no "lanes lists a registered lane as live" "$lanes"
fi

printf '== descriptions ==\n'

# Descriptions live under the fixed lane-mail root, so these run against a
# scratch copy of the scripts with the root line pointed at a temp dir.
cp -R "$repo_dir/scripts" "$scratch/scripts"
mkdir -p "$scratch/mods/lane-complete" "$scratch/root"
cp -R "$repo_dir/mods/lane-complete/bin" "$scratch/mods/lane-complete/bin"
sed -i "s|^LANE_MAIL_ROOT=.*|LANE_MAIL_ROOT=$scratch/root|" "$scratch/scripts/lane-mail-lib.sh"
sc="$scratch/scripts/lane-mail.sh"
about_file="$scratch/root/agents/alpha/about"

out="$("$sc" describe alpha "the alpha widget repo" 2>&1)"; rc=$?
if (( rc == 0 )) && [[ "$(cat "$about_file" 2>/dev/null)" == "the alpha widget repo" ]]; then
    ok "describe stores the text with the lane's mailbox"
else
    no "describe stores the text with the lane's mailbox" "rc=$rc: $out"
fi
"$sc" describe @alpha "the alpha widget repo, v2" >/dev/null 2>&1
if [[ "$(cat "$about_file" 2>/dev/null)" == "the alpha widget repo, v2" ]]; then
    ok "describe accepts a leading @ and replaces the text"
else
    no "describe accepts a leading @ and replaces the text"
fi

# Registration is per session; the description must outlive it.
CLAUDE_CODE_SESSION_ID="$sid" "$sc" register alpha >/dev/null 2>&1
CLAUDE_CODE_SESSION_ID="$sid" "$sc" unregister >/dev/null 2>&1
CLAUDE_CODE_SESSION_ID="$sid2" "$sc" register alpha >/dev/null 2>&1
if [[ "$(cat "$about_file" 2>/dev/null)" == "the alpha widget repo, v2" ]]; then
    ok "register without --about keeps the existing description"
else
    no "register without --about keeps the existing description"
fi

lanes="$("$sc" lanes 2>&1)"
if grep -q $'^live\talpha\tthe alpha widget repo, v2\t' <<<"$lanes"; then
    ok "lanes shows the description, and it outlived the first session"
else
    no "lanes shows the description, and it outlived the first session" "$lanes"
fi

out="$(CLAUDE_CODE_SESSION_ID="$sid2" "$sc" register beta --about "the beta gadget repo" 2>&1)"; rc=$?
if (( rc == 0 )) && [[ "$(cat "$scratch/root/agents/beta/about" 2>/dev/null)" == "the beta gadget repo" ]] &&
    [[ "$(CLAUDE_CODE_SESSION_ID="$sid2" "$sc" registration)" == beta ]]; then
    ok "register --about registers and describes"
else
    no "register --about registers and describes" "rc=$rc: $out"
fi
CLAUDE_CODE_SESSION_ID="$sid2" "$sc" register --about "the beta gadget repo, again" beta >/dev/null 2>&1
if [[ "$(cat "$scratch/root/agents/beta/about" 2>/dev/null)" == "the beta gadget repo, again" ]]; then
    ok "register takes --about before the lane too"
else
    no "register takes --about before the lane too"
fi

"$sc" describe beta "" >/dev/null 2>&1
if [[ ! -e "$scratch/root/agents/beta/about" ]]; then
    ok "describe with empty text clears the description"
else
    no "describe with empty text clears the description"
fi

refuses() {  # refuses <label> <lane> <text>
    local before
    before="$(cat "$about_file" 2>/dev/null)"
    if "$sc" describe "$2" "$3" >/dev/null 2>&1; then
        no "$1" "was accepted"
    elif [[ "$(cat "$about_file" 2>/dev/null)" != "$before" ]]; then
        no "$1" "the stored text changed"
    else
        ok "$1"
    fi
}
refuses "a newline in the text is refused" alpha $'one\ntwo'
refuses "a tab in the text is refused" alpha $'one\ttwo'
refuses "text over 200 characters is refused" alpha "$(printf 'x%.0s' {1..201})"
refuses "a remote lane is refused" alpha:somehost "the far alpha"
if "$sc" describe alpha "$(printf 'x%.0s' {1..200})" >/dev/null 2>&1; then
    ok "text of exactly 200 characters is accepted"
else
    no "text of exactly 200 characters is accepted"
fi
if printf 'one\0two' | "$sc" describe alpha - >/dev/null 2>&1; then
    no "a NUL in the text is refused" "was accepted"
else
    ok "a NUL in the text is refused"
fi
if printf 'from stdin\n' | "$sc" describe alpha - >/dev/null 2>&1 &&
    [[ "$(cat "$about_file")" == "from stdin" ]]; then
    ok "describe - reads one line from stdin"
else
    no "describe - reads one line from stdin"
fi
if printf 'a\nb\n' | "$sc" describe alpha - >/dev/null 2>&1; then
    no "multi-line stdin is refused" "was accepted"
else
    ok "multi-line stdin is refused"
fi
out="$(CLAUDE_CODE_SESSION_ID="$sid2" "$sc" register gamma --about $'a\tb' 2>&1)"; rc=$?
if (( rc != 0 )) && [[ "$(CLAUDE_CODE_SESSION_ID="$sid2" "$sc" registration)" == beta ]]; then
    ok "register --about with bad text refuses before registering"
else
    no "register --about with bad text refuses before registering" "rc=$rc: $out"
fi

nr_home="$scratch/noreply-home"; mkdir -p "$nr_home"
nr_sid="$sid-noreply"; dir_sids+=("$nr_sid")
out="$(HOME="$nr_home" CLAUDE_CODE_SESSION_ID="$nr_sid" "$sc" register noreply \
    --about "one way" --dir /tmp/lane-mail-test-proj/noreply 2>&1)"; rc=$?
if (( rc != 0 )) && [[ "$out" == *"reserved for one-way mail"* ]]; then
    ok "register noreply is refused as the one-way sentinel"
else
    no "register noreply is refused as the one-way sentinel" "rc=$rc: $out"
fi
if [[ ! -e "/tmp/claude-$(id -u)/lane-mail-lanes/$nr_sid" && ! -e "$nr_home/.local/state/fork-sandbox/lanes.json" \
        && ! -e "$scratch/root/agents/noreply/about" ]]; then
    ok "the refused register noreply wrote nothing"
else
    no "the refused register noreply wrote nothing"
fi

printf '== worlds ==\n'

world_file="$scratch/root/agents/alpha/world"
world_sid="$sid-world"; dir_sids+=("$world_sid")
world_register() { CLAUDE_CODE_SESSION_ID="$world_sid" "$sc" register "$@" >"$scratch/world.out" 2>"$scratch/world.err"; }
world_cmd="$scratch/world-command"
cat > "$world_cmd" <<'SH'
#!/usr/bin/env bash
[[ $# == 2 && "$1" == which && "$2" == '$HOME' ]] || exit 2
if IFS= read -r ignored; then exit 3; fi
printf 'north-2\nignored second line\n'
SH
chmod +x "$world_cmd"

if LANE_MAIL_WORLD_CMD="$scratch/missing" world_register alpha --world north &&
    [[ "$(<"$world_file")" == north && ! -s "$scratch/world.err" ]]; then
    ok "explicit world takes precedence over discovery"
else
    no "explicit world takes precedence over discovery"
fi
if CLAUDE_CODE_SESSION_ID="$world_sid" "$sc" unregister >/dev/null &&
    world_register alpha && [[ "$(<"$world_file")" == north && ! -s "$scratch/world.err" ]]; then
    ok "world survives unregister and registration without a source"
else
    no "world survives unregister and registration without a source"
fi
# shellcheck disable=SC2016  # $HOME must reach the command unexpanded
world_cmd_line="$world_cmd  which"$'\t''$HOME'
if LANE_MAIL_WORLD_CMD="$world_cmd_line" world_register alpha <<<"unexpected input" &&
    [[ "$(<"$world_file")" == north-2 && "$(<"$scratch/world.err")" == *"north -> north-2"* ]] &&
    [[ $(wc -l < "$scratch/world.err") == 1 ]]; then
    ok "discovery splits its arguments on whitespace without expansion, ignores stdin, reads the first line and reports changes"
else
    no "discovery splits its arguments on whitespace without expansion, ignores stdin, reads the first line and reports changes" "$(<"$scratch/world.err")"
fi
if LANE_MAIL_WORLD_CMD="$world_cmd_line" world_register alpha && [[ ! -s "$scratch/world.err" ]]; then
    ok "registering the same world is silent on stderr"
else
    no "registering the same world is silent on stderr"
fi

for invalid in "" North 2north "north east" "$(printf 'a%.0s' {1..33})"; do
    if world_register refused --world "$invalid" ||
        [[ "$(CLAUDE_CODE_SESSION_ID="$world_sid" "$sc" registration)" != alpha ]] ||
        [[ -e "$scratch/root/agents/refused" ]] ||
        "$sc" lanes --world "$invalid" >/dev/null 2>&1; then
        no "register and lanes refuse invalid world '$invalid' without writing"
    else
        ok "register and lanes refuse invalid world '$invalid' without writing"
    fi
done
if world_register alpha:host --world north; then
    no "register --world refuses a remote lane"
else
    ok "register --world refuses a remote lane"
fi
if world_register refused --world BAD --world good ||
    [[ "$(CLAUDE_CODE_SESSION_ID="$world_sid" "$sc" registration)" != alpha ||
       -e "$scratch/root/agents/refused" ]]; then
    no "an invalid world is refused even when followed by a valid world"
else
    ok "an invalid world is refused even when followed by a valid world"
fi

for failure in invalid empty nul nonzero timeout inherited-stdout; do
    case "$failure" in
        invalid) body="printf 'Bad world\\n'"; reason="invalid or empty world" ;;
        empty) body="printf '\\nvalid\\n'"; reason="invalid or empty world" ;;
        nul) body="printf 'nor\\0th\\n'"; reason="invalid or empty world" ;;
        nonzero) body="printf 'valid\\n'; echo noise >&2; exit 9"; reason="failed (exit 9)" ;;
        timeout) body="printf 'valid\\n'; sleep 30"; reason="timed out" ;;
        inherited-stdout) body="sleep 8 & printf 'valid\\n'"; reason="timed out" ;;
    esac
    printf '#!/usr/bin/env bash\n%s\n' "$body" > "$world_cmd"
    if LANE_MAIL_WORLD_CMD="$world_cmd" world_register alpha &&
        [[ "$(<"$world_file")" == north-2 && "$(<"$scratch/world.err")" == *"$reason"* ]] &&
        [[ $(wc -l < "$scratch/world.err") == 1 ]]; then
        ok "$failure discovery leaves an existing world alone and warns once"
    else
        no "$failure discovery leaves an existing world alone and warns once" "$(<"$scratch/world.err")"
    fi
done

world_home="$scratch/world-home"
if HOME="$world_home" world_register alpha --dir /project --world north &&
    [[ "$(<"$scratch/world.err")" == *"north-2 -> north"* && $(wc -l < "$scratch/world.err") == 1 ]] &&
    HOME="$world_home" LANE_MAIL_WORLD_CMD=/bin/false world_register alpha --dir /project &&
    [[ "$(<"$scratch/world.err")" == *"failed (exit 1)" && $(wc -l < "$scratch/world.err") == 1 ]] &&
    HOME="$world_home" world_register alpha --world north-2; then
    ok "register --dir still reports world changes and discovery failures once"
else
    no "register --dir still reports world changes and discovery failures once"
fi

printf '#!/usr/bin/env bash\nprintf "Invalid\\n"\n' > "$world_cmd"
if LANE_MAIL_WORLD_CMD="$world_cmd" world_register worldless &&
    [[ ! -e "$scratch/root/agents/worldless/world" ]]; then
    ok "failed discovery on a new lane leaves it worldless"
else
    no "failed discovery on a new lane leaves it worldless"
fi

mkdir -p "$scratch/world-config" "$scratch/root/threads/world-fixture"
printf 'farhost far-dest\n' > "$scratch/world-config/lane-mail-peers"
printf 'From: @alpha:farhost\n\n' > "$scratch/root/threads/world-fixture/fixture.msg"
world_lanes() { FORK_SANDBOX_CONFIG_DIR="$scratch/world-config" "$sc" lanes "$@"; }

race_lane=racing-world
race_sid="$sid-world-race"; dir_sids+=("$race_sid")
race_description() { world_lanes --world "$1" | awk -F '\t' '$2 == "racing-world" { print $3 }'; }
cat > "$world_cmd" <<'SH'
#!/usr/bin/env bash
ready="${0%/*}/world-ready"
touch "$ready"
until [[ -f "${0%/*}/world-release" ]]; do sleep 0.02; done
printf 'south\n'
SH
CLAUDE_CODE_SESSION_ID="$race_sid" "$sc" register "$race_lane" --about north-only --world north >/dev/null
CLAUDE_CODE_SESSION_ID="$race_sid" LANE_MAIL_WORLD_CMD="$world_cmd" \
    "$sc" register "$race_lane" --about south-only >"$scratch/race.out" 2>"$scratch/race.err" &
race_pid=$!
for (( attempt=0; attempt<100; attempt++ )); do
    [[ -f "$scratch/world-ready" ]] && break
    sleep 0.02
done
if [[ -f "$scratch/world-ready" && "$(race_description north)" == north-only ]] &&
    CLAUDE_CODE_SESSION_ID="$race_sid" "$sc" register "$race_lane" --about east-only --world east >/dev/null 2>&1 &&
    [[ "$(race_description east)" == east-only ]]; then
    ok "pending discovery leaves the last completed registration visible"
else
    no "pending discovery leaves the last completed registration visible"
fi
touch "$scratch/world-release"
if wait "$race_pid" && [[ "$(race_description south)" == south-only && -z "$(race_description east)" ]]; then
    ok "the discovered world and description are published together"
else
    no "the discovered world and description are published together"
fi

lanes="$(world_lanes)"
if awk -F '\t' '
    NF != 5 { bad = 1 }
    $2 == "alpha" && $5 == "north-2" { a = 1 }
    $2 == "worldless" && $5 == "" { w = 1 }
    $1 == "remote" && $2 == "alpha:farhost" && $5 == "" { r = 1 }
    $1 == "peer" && $2 == "farhost" && $5 == "" { p = 1 }
    END { exit !(a && w && r && p && !bad) }
' <<<"$lanes"; then
    ok "lanes emits five columns including empty worlds"
else
    no "lanes emits five columns including empty worlds" "$lanes"
fi
if [[ "$(world_lanes --world north-2)" == "$(awk -F '\t' '$2 == "alpha"' <<<"$lanes")" &&
    -z "$(world_lanes --world north)" ]]; then
    ok "lanes --world retains only rows with the exact recorded world"
else
    no "lanes --world retains only rows with the exact recorded world"
fi

printf '== set-world (no session) ==\n'

sw_sid="$sid-set-world"; dir_sids+=("$sw_sid")
sw_reg="/tmp/claude-$(id -u)/lane-mail-lanes/$sw_sid"
sw_file="$scratch/root/agents/setw/world"
set_world() { CLAUDE_CODE_SESSION_ID="$sw_sid" "$sc" set-world "$@" >"$scratch/sw.out" 2>"$scratch/sw.err"; }
mkdir -p "$scratch/root/agents/setw"
if set_world @setw north && [[ "$(<"$sw_file")" == north && ! -s "$scratch/sw.err" && ! -s "$scratch/sw.out" ]]; then
    ok "set-world sets a mailbox lane's world silently, accepting a leading @"
else
    no "set-world sets a mailbox lane's world silently, accepting a leading @" "$(<"$scratch/sw.err")"
fi
if set_world setw north && [[ "$(<"$sw_file")" == north && ! -s "$scratch/sw.err" ]]; then
    ok "set-world to the same world is silent"
else
    no "set-world to the same world is silent" "$(<"$scratch/sw.err")"
fi
if set_world setw setw-west && [[ "$(<"$sw_file")" == setw-west && "$(<"$scratch/sw.err")" == *"north -> setw-west"* ]] &&
    [[ $(wc -l < "$scratch/sw.err") == 1 ]]; then
    ok "set-world notes a changed world once"
else
    no "set-world notes a changed world once" "$(<"$scratch/sw.err")"
fi
if [[ "$(world_lanes --world setw-west | cut -f2)" == setw ]] &&
    world_lanes | awk -F '\t' '$2 == "setw" && $5 == "setw-west" { f = 1 } END { exit !f }'; then
    ok "a world set by set-world shows in lanes and lanes --world"
else
    no "a world set by set-world shows in lanes and lanes --world"
fi
if set_world setw "" && [[ ! -e "$sw_file" && "$(<"$scratch/sw.err")" == *"setw-west -> (none)"* ]] &&
    set_world setw "" && [[ ! -s "$scratch/sw.err" ]] &&
    [[ -z "$(world_lanes --world setw-west)" ]]; then
    ok "set-world \"\" clears the world, and is silent when already clear"
else
    no "set-world \"\" clears the world, and is silent when already clear" "$(<"$scratch/sw.err")"
fi
# A lane that is registered but has no mailbox directory yet.
swr_sid="$sid-set-world-reg"; dir_sids+=("$swr_sid")
CLAUDE_CODE_SESSION_ID="$swr_sid" "$sc" register setw-reg >/dev/null 2>&1
rm -rf -- "$scratch/root/agents/setw-reg"
if set_world setw-reg north && [[ "$(<"$scratch/root/agents/setw-reg/world")" == north ]]; then
    ok "set-world accepts a registered lane with no mailbox, creating its world file"
else
    no "set-world accepts a registered lane with no mailbox, creating its world file" "$(<"$scratch/sw.err")"
fi
if (( EUID != 0 )); then
    printf 'south\n' > "$sw_file"
    chmod 000 "$sw_file"
    if set_world setw "" && [[ ! -e "$sw_file" && "$(<"$scratch/sw.err")" == *"-> (none)"* ]]; then
        ok "set-world \"\" removes an unreadable world file"
    else
        no "set-world \"\" removes an unreadable world file" "$(<"$scratch/sw.err")"
    fi
    rm -f -- "$sw_file"
fi
for bad in "setw:host" all @all noreply "Bad" ""; do
    if set_world "$bad" north || [[ -e "$scratch/root/agents/setw/world" ]] ||
        [[ "$(<"$scratch/sw.err")" != "lane-mail: bad lane name '$bad'"* ]]; then
        no "set-world refuses lane '$bad' without writing" "$(<"$scratch/sw.err")"
    else
        ok "set-world refuses lane '$bad' without writing"
    fi
done
for invalid in North "north east" "$(printf 'a%.0s' {1..33})"; do
    if set_world setw "$invalid" || [[ -e "$scratch/root/agents/setw/world" ]] ||
        [[ "$(<"$scratch/sw.err")" != "lane-mail: invalid world"* ]]; then
        no "set-world refuses invalid world '$invalid' without writing" "$(<"$scratch/sw.err")"
    else
        ok "set-world refuses invalid world '$invalid' without writing"
    fi
done
if set_world typo-lane north || [[ -e "$scratch/root/agents/typo-lane" || "$(<"$scratch/sw.err")" != *"not a lane"* ]]; then
    no "set-world refuses a lane that does not exist, creating no mailbox"
else
    ok "set-world refuses a lane that does not exist, creating no mailbox"
fi
if [[ ! -e "$sw_reg" ]]; then
    ok "set-world writes no session registration"
else
    no "set-world writes no session registration"
fi
if set_world setw || [[ "$(<"$scratch/sw.err")" != "Usage: lane-mail.sh set-world"* ]]; then
    no "set-world with one argument is a usage error" "$(<"$scratch/sw.err")"
else
    ok "set-world with one argument is a usage error"
fi

printf '== lanes.json: register --dir (write path) ==\n'

lanes_home="$(mktemp -d)"
dir_homes+=("$lanes_home")
lanes_json="$lanes_home/.local/state/fork-sandbox/lanes.json"

dir_sids+=("$sid-dir1")
out="$(HOME="$lanes_home" CLAUDE_CODE_SESSION_ID="$sid-dir1" "$lane_mail" register fe --dir /tmp/lane-mail-test-proj/a 2>&1)"; rc=$?
got="$(json_value "$lanes_json" /tmp/lane-mail-test-proj/a 2>&1)"
if (( rc == 0 )) && [[ "$got" == fe ]]; then
    ok "register --dir creates the file and parent directory and records the entry"
else
    no "register --dir creates the file and parent directory and records the entry" "rc=$rc out=$out got=$got"
fi

dir_sids+=("$sid-dir2")
HOME="$lanes_home" CLAUDE_CODE_SESSION_ID="$sid-dir2" "$lane_mail" register be --dir /tmp/lane-mail-test-proj/b >/dev/null 2>&1
got_a="$(json_value "$lanes_json" /tmp/lane-mail-test-proj/a 2>&1)"
got_b="$(json_value "$lanes_json" /tmp/lane-mail-test-proj/b 2>&1)"
if [[ "$got_a" == fe && "$got_b" == be ]]; then
    ok "registering a second directory leaves the first entry intact"
else
    no "registering a second directory leaves the first entry intact" "a=$got_a b=$got_b"
fi

# A trailing slash is not part of the key: "/c/" and "/c" write the same entry.
dir_sids+=("$sid-dir3")
HOME="$lanes_home" CLAUDE_CODE_SESSION_ID="$sid-dir3" "$lane_mail" register ce --dir /tmp/lane-mail-test-proj/c/ >/dev/null 2>&1
got="$(json_value "$lanes_json" /tmp/lane-mail-test-proj/c 2>&1)"
if [[ "$got" == ce ]] && ! grep -q '/c/"' "$lanes_json"; then
    ok "a trailing slash is dropped from the key on write"
else
    no "a trailing slash is dropped from the key on write" "got=$got"
fi

# A relative --dir is refused before anything -- the session registration
# included -- is written.
cp -- "$lanes_json" "$lanes_json.bak"
dir_sids+=("$sid-dir4")
out="$(HOME="$lanes_home" CLAUDE_CODE_SESSION_ID="$sid-dir4" "$lane_mail" register de --dir relative/path 2>&1)"; rc=$?
if (( rc != 0 )) && cmp -s -- "$lanes_json" "$lanes_json.bak" &&
    ! HOME="$lanes_home" CLAUDE_CODE_SESSION_ID="$sid-dir4" "$lane_mail" registration >/dev/null 2>&1; then
    ok "a relative --dir is refused, with lanes.json and the session unchanged"
else
    no "a relative --dir is refused, with lanes.json and the session unchanged" "rc=$rc: $out"
fi

# A malformed lanes.json is refused and left byte-identical. Uses its own
# scratch $HOME (not $lanes_home, which the lane-for tests below still need
# intact) since this deliberately corrupts the file.
malformed_home="$(mktemp -d)"
dir_homes+=("$malformed_home")
malformed_json="$malformed_home/.local/state/fork-sandbox/lanes.json"
mkdir -p -- "$(dirname -- "$malformed_json")"
printf 'not json' > "$malformed_json"
cp -- "$malformed_json" "$malformed_json.bak"
dir_sids+=("$sid-dir5")
out="$(HOME="$malformed_home" CLAUDE_CODE_SESSION_ID="$sid-dir5" "$lane_mail" register ee --dir /tmp/lane-mail-test-proj/e 2>&1)"; rc=$?
if (( rc != 0 )) && cmp -s -- "$malformed_json" "$malformed_json.bak" && [[ "$out" == *lanes.json* ]]; then
    ok "a malformed lanes.json is refused and left byte-identical"
else
    no "a malformed lanes.json is refused and left byte-identical" "rc=$rc: $out"
fi
if [[ ! -e "/tmp/claude-$(id -u)/lane-mail-lanes/$sid-dir5" ]]; then
    ok "a malformed lanes.json refuses before the session is registered"
else
    no "a malformed lanes.json refuses before the session is registered" "registration written"
fi

printf '== lanes.json: register --dir failure handling ==\n'

# A flock that fails (e.g. an incompatible one earlier on PATH) must stop
# the update cold -- not fall through to an unlocked read-modify-write that
# exits 0 as if nothing were wrong.
fake_bin="$(mktemp -d)"
dir_homes+=("$fake_bin")
cat > "$fake_bin/flock" <<'EOF'
#!/bin/sh
exit 1
EOF
chmod +x "$fake_bin/flock"

flock_fail_home="$(mktemp -d)"
dir_homes+=("$flock_fail_home")
flock_fail_json="$flock_fail_home/.local/state/fork-sandbox/lanes.json"
dir_sids+=("$sid-dir6")
out="$(PATH="$fake_bin:$PATH" HOME="$flock_fail_home" CLAUDE_CODE_SESSION_ID="$sid-dir6" \
    "$lane_mail" register ff --dir /tmp/lane-mail-test-proj/f 2>&1)"; rc=$?
if (( rc != 0 )) && ! json_value "$flock_fail_json" /tmp/lane-mail-test-proj/f >/dev/null 2>&1; then
    ok "a flock failure refuses the write instead of racing unlocked"
else
    no "a flock failure refuses the write instead of racing unlocked" "rc=$rc out=$out"
fi

# A failing rename (e.g. the target filesystem is full or read-only) must
# also be reported, not silently swallowed with the entry never recorded
# and a stray temp file left behind.
fake_bin2="$(mktemp -d)"
dir_homes+=("$fake_bin2")
cat > "$fake_bin2/mv" <<'EOF'
#!/bin/sh
exit 1
EOF
chmod +x "$fake_bin2/mv"

mv_fail_home="$(mktemp -d)"
dir_homes+=("$mv_fail_home")
mv_fail_json="$mv_fail_home/.local/state/fork-sandbox/lanes.json"
mv_fail_dir="$mv_fail_home/.local/state/fork-sandbox"
dir_sids+=("$sid-dir7")
out="$(PATH="$fake_bin2:$PATH" HOME="$mv_fail_home" CLAUDE_CODE_SESSION_ID="$sid-dir7" \
    "$lane_mail" register gg --dir /tmp/lane-mail-test-proj/g 2>&1)"; rc=$?
leftover="$(find "$mv_fail_dir" -maxdepth 1 -name '.lanes.json.*' 2>/dev/null)"
if (( rc != 0 )) && ! json_value "$mv_fail_json" /tmp/lane-mail-test-proj/g >/dev/null 2>&1 &&
    [[ -z "$leftover" ]]; then
    ok "a failing rename refuses the write and leaves no temp file behind"
else
    no "a failing rename refuses the write and leaves no temp file behind" "rc=$rc out=$out leftover=$leftover"
fi

printf '== lanes.json: register --dir concurrency ==\n'

conc_home="$(mktemp -d)"
dir_homes+=("$conc_home")
conc_json="$conc_home/.local/state/fork-sandbox/lanes.json"
n=24
conc_pids=()
for i in $(seq 1 "$n"); do
    dir_sids+=("$sid-conc-$i")
    ( HOME="$conc_home" CLAUDE_CODE_SESSION_ID="$sid-conc-$i" \
        "$lane_mail" register "lane$i" --dir "/tmp/lane-mail-test-proj/conc/$i" >/dev/null 2>&1 ) &
    conc_pids+=("$!")
done
for pid in "${conc_pids[@]}"; do wait "$pid" || true; done

missing=0
for i in $(seq 1 "$n"); do
    got="$(json_value "$conc_json" "/tmp/lane-mail-test-proj/conc/$i" 2>/dev/null)"
    [[ "$got" == "lane$i" ]] || missing=$(( missing + 1 ))
done
if (( missing == 0 )); then
    ok "$n parallel register --dir calls (distinct directories) all land in lanes.json"
else
    no "$n parallel register --dir calls (distinct directories) all land in lanes.json" "$missing of $n missing or wrong"
fi

printf '== lanes.json: lane-for (lookup verb) ==\n'

got="$(HOME="$lanes_home" "$lane_mail" lane-for /tmp/lane-mail-test-proj/a 2>&1)"; rc=$?
if (( rc == 0 )) && [[ "$got" == fe ]]; then
    ok "lane-for hits a known directory"
else
    no "lane-for hits a known directory" "rc=$rc: $got"
fi

# The lookup side normalizes a trailing slash too, independent of the write
# side's own normalization (exercised above with a different directory).
got="$(HOME="$lanes_home" "$lane_mail" lane-for /tmp/lane-mail-test-proj/a/ 2>&1)"; rc=$?
if (( rc == 0 )) && [[ "$got" == fe ]]; then
    ok "a trailing slash is dropped from the key on lookup"
else
    no "a trailing slash is dropped from the key on lookup" "rc=$rc: $got"
fi

out="$(HOME="$lanes_home" "$lane_mail" lane-for /tmp/lane-mail-test-proj/nope 2>&1)"; rc=$?
if (( rc == 1 )) && [[ -z "$out" ]]; then
    ok "lane-for misses an unknown directory with exit 1 and no output"
else
    no "lane-for misses an unknown directory with exit 1 and no output" "rc=$rc: $out"
fi

empty_home="$(mktemp -d)"
dir_homes+=("$empty_home")
out="$(HOME="$empty_home" "$lane_mail" lane-for /tmp/lane-mail-test-proj/a 2>&1)"; rc=$?
if (( rc == 1 )) && [[ -z "$out" ]]; then
    ok "lane-for with no lanes.json yet exits 1 with no output"
else
    no "lane-for with no lanes.json yet exits 1 with no output" "rc=$rc: $out"
fi

out="$(HOME="$lanes_home" "$lane_mail" lane-for 2>&1)"; rc=$?
if (( rc == 2 )); then
    ok "lane-for with no argument is a usage error"
else
    no "lane-for with no argument is a usage error" "rc=$rc: $out"
fi

out="$(HOME="$malformed_home" "$lane_mail" lane-for /tmp/lane-mail-test-proj/a 2>&1)"; rc=$?
if (( rc != 0 )) && [[ -n "$out" ]]; then
    ok "lane-for on a malformed lanes.json is an error on stderr, non-zero"
else
    no "lane-for on a malformed lanes.json is an error on stderr, non-zero" "rc=$rc: $out"
fi

printf '== lanes.json: set-lane-for (no session) ==\n'

slf_home="$(mktemp -d)"
dir_homes+=("$slf_home")
slf_json="$slf_home/.local/state/fork-sandbox/lanes.json"
slf_sid="$sid-set-lane-for"; dir_sids+=("$slf_sid")
slf() { HOME="$slf_home" CLAUDE_CODE_SESSION_ID="$slf_sid" "$sc" set-lane-for "$@"; }
out="$(slf /tmp/lane-mail-test-proj/s1 @not-yet-a-lane 2>&1)"; rc=$?
if (( rc == 0 )) && [[ "$(json_value "$slf_json" /tmp/lane-mail-test-proj/s1)" == not-yet-a-lane ]]; then
    ok "set-lane-for records a lane that does not exist yet, leading @ dropped"
else
    no "set-lane-for records a lane that does not exist yet, leading @ dropped" "rc=$rc: $out"
fi
slf /tmp/lane-mail-test-proj/s2/ second >/dev/null 2>&1
got1="$(HOME="$slf_home" "$sc" lane-for /tmp/lane-mail-test-proj/s1 2>&1)"
got2="$(HOME="$slf_home" "$sc" lane-for /tmp/lane-mail-test-proj/s2 2>&1)"
got3="$(HOME="$slf_home" "$sc" lane-for /tmp/lane-mail-test-proj/s2/ 2>&1)"
if [[ "$got1" == not-yet-a-lane && "$got2" == second && "$got3" == second ]] &&
    ! grep -q '/s2/"' "$slf_json"; then
    ok "set-lane-for round-trips through lane-for, trailing slash included, other entries intact"
else
    no "set-lane-for round-trips through lane-for, trailing slash included, other entries intact" "$got1 $got2 $got3"
fi
slf /tmp/lane-mail-test-proj/s1 renamed >/dev/null 2>&1
if [[ "$(HOME="$slf_home" "$sc" lane-for /tmp/lane-mail-test-proj/s1)" == renamed &&
      "$(HOME="$slf_home" "$sc" lane-for /tmp/lane-mail-test-proj/s2)" == second ]]; then
    ok "set-lane-for re-points an existing directory"
else
    no "set-lane-for re-points an existing directory"
fi
cp -- "$slf_json" "$slf_json.bak"
for args in "relative/path x" "/tmp/lane-mail-test-proj/s3 x:host" "/tmp/lane-mail-test-proj/s3 all" \
            "/tmp/lane-mail-test-proj/s3 @noreply" "/tmp/lane-mail-test-proj/s3 Bad" "/tmp/lane-mail-test-proj/s3"; do
    # shellcheck disable=SC2086  # split the fixture into arguments
    out="$(slf $args 2>&1)"; rc=$?
    case "$args" in
        relative*) want="needs an absolute path" ;;
        *" all"|*" @noreply") want="is reserved" ;;
        *" "*) want="bad lane name" ;;
        *) want="Usage: lane-mail.sh set-lane-for" ;;
    esac
    if (( rc == 2 )) && [[ "$out" == *"$want"* ]] && cmp -s -- "$slf_json" "$slf_json.bak"; then
        ok "set-lane-for refuses '$args' with lanes.json unchanged"
    else
        no "set-lane-for refuses '$args' with lanes.json unchanged" "rc=$rc: $out"
    fi
done
out="$(HOME="$malformed_home" "$sc" set-lane-for /tmp/lane-mail-test-proj/e x 2>&1)"; rc=$?
if (( rc != 0 )) && cmp -s -- "$malformed_json" "$malformed_json.bak" && [[ "$out" == *lanes.json* ]]; then
    ok "set-lane-for leaves a malformed lanes.json byte-identical"
else
    no "set-lane-for leaves a malformed lanes.json byte-identical" "rc=$rc: $out"
fi
if [[ ! -e "/tmp/claude-$(id -u)/lane-mail-lanes/$slf_sid" && ! -e "$scratch/root/agents/not-yet-a-lane" ]]; then
    ok "set-lane-for writes no session registration and no mailbox"
else
    no "set-lane-for writes no session registration and no mailbox"
fi

printf '\n%d passed, %d failed\n' "$pass" "$fail"
(( fail == 0 ))
