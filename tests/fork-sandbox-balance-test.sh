#!/usr/bin/env bash
# fork-sandbox-balance-test.sh -- fs_balance_claude_credential, the shared
# lib function fork-sandbox.sh's local path and fork-sandbox-k8s.sh's direct
# entry point both call to pick a Claude credential from an operator
# configured pool via a headroom hook.
#
# This suite is a unit test of the lib function itself, sourced directly and
# called with fixture config dirs and fake hook executables -- it does not
# launch a real sandboxed run. The two call sites (fork-sandbox.sh wiring,
# run.env keys; fork-sandbox-k8s.sh wiring, --claude-credentials there) are
# covered by fork-sandbox-claude-credentials-test.sh and
# fork-sandbox-k8s-test.sh respectively, per the brief's commit sequence.
#
# Usage: tests/fork-sandbox-balance-test.sh

# shellcheck disable=SC2016  # literal shell snippets handed to fake_hook are intentional
set -uo pipefail

repo_dir="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
# shellcheck source-path=SCRIPTDIR/../scripts
# shellcheck source=../scripts/fork-sandbox-lib.sh
# shellcheck disable=SC1091  # plain shellcheck cannot follow it; use -x
source "$repo_dir/scripts/fork-sandbox-lib.sh"

pass=0
fail=0
tmpdirs=()

cleanup() {
    local d
    for d in "${tmpdirs[@]-}"; do
        [[ -n "$d" && -d "$d" ]] && rm -rf -- "$d"
    done
}
trap cleanup EXIT

ok() { printf '  ok    %s\n' "$1"; pass=$(( pass + 1 )); }
no() { printf '  FAIL  %s\n' "$1"; [[ -n "${2:-}" ]] && printf '        %s\n' "$2"; fail=$(( fail + 1 )); }

contains() {
    local label="$1" needle="$2" hay="$3"
    case "$hay" in
        *"$needle"*) ok "$label" ;;
        *) no "$label" "expected to find '$needle' in: $hay" ;;
    esac
}

newdir() {
    local d
    d="$(mktemp -d)"
    tmpdirs+=("$d")
    printf '%s' "$d"
}

# A fake credential file -- content never matters to the balancer, only the
# path does; the hook and the balancer both only ever handle paths.
fake_cred() {
    local dir="$1" name="$2" path
    path="$dir/$name"
    printf '{"claudeAiOauth":{"accessToken":"fixture-%s"}}\n' "$name" > "$path"
    printf '%s' "$path"
}

# A fake hook executable named fork-sandbox-headroom-<name>, in its own PATH
# dir. $1 = name, $2 = script body (the hook's own logic, referencing "$@"
# for the candidate argv).
fake_hook() {
    local name="$1" body="$2" bindir
    bindir="$(newdir)"
    cat > "$bindir/fork-sandbox-headroom-$name" <<HOOK
#!/usr/bin/env bash
$body
HOOK
    chmod +x "$bindir/fork-sandbox-headroom-$name"
    printf '%s' "$bindir"
}

config_dir=""
script_dir="$repo_dir/scripts"

run_balance() {
    fs_balance_claude_credential "$config_dir" "$script_dir"
}

printf '== not configured at all: empty output, exit 0, no hook invoked ==\n'
config_dir="$(newdir)"
out="$(run_balance)"; rc=$?
if (( rc == 0 )) && [[ -z "$out" ]]; then
    ok "no pool/hook configured: exits 0 with empty stdout"
else
    no "no pool/hook configured: exits 0 with empty stdout" "rc=$rc out='$out'"
fi

printf '\n== config errors, each refused loudly ==\n'

# CLAUDE_CREDENTIALS and CLAUDE_CREDENTIAL_POOL both set.
config_dir="$(newdir)"
cred_a="$(fake_cred "$config_dir" a.json)"
cred_b="$(fake_cred "$config_dir" b.json)"
{
    printf 'CLAUDE_CREDENTIALS=%s\n' "$cred_a"
    printf 'CLAUDE_CREDENTIAL_POOL=%s\n' "$cred_b"
    printf 'CLAUDE_HEADROOM_HOOK=fake\n'
} > "$config_dir/claude.env"
err="$(run_balance 2>&1 1>/dev/null)"; rc=$?
if (( rc != 0 )); then
    contains "CLAUDE_CREDENTIALS + CLAUDE_CREDENTIAL_POOL both set is refused" \
        "both CLAUDE_CREDENTIALS and" "$err"
else
    no "CLAUDE_CREDENTIALS + CLAUDE_CREDENTIAL_POOL both set is refused" "exited 0: $err"
fi

# Pool without hook.
config_dir="$(newdir)"
cred_a="$(fake_cred "$config_dir" a.json)"
printf 'CLAUDE_CREDENTIAL_POOL=%s\n' "$cred_a" > "$config_dir/claude.env"
err="$(run_balance 2>&1 1>/dev/null)"; rc=$?
if (( rc != 0 )); then
    contains "pool without hook is refused" "without" "$err"
else
    no "pool without hook is refused" "exited 0: $err"
fi

# Hook without pool.
config_dir="$(newdir)"
printf 'CLAUDE_HEADROOM_HOOK=fake\n' > "$config_dir/claude.env"
err="$(run_balance 2>&1 1>/dev/null)"; rc=$?
if (( rc != 0 )); then
    contains "hook without pool is refused" "without" "$err"
else
    no "hook without pool is refused" "exited 0: $err"
fi

# Bad hook name shape (uppercase, leading hyphen, underscore).
for bad_name in Fake -fake fake_hook; do
    config_dir="$(newdir)"
    cred_a="$(fake_cred "$config_dir" a.json)"
    {
        printf 'CLAUDE_CREDENTIAL_POOL=%s\n' "$cred_a"
        printf 'CLAUDE_HEADROOM_HOOK=%s\n' "$bad_name"
    } > "$config_dir/claude.env"
    err="$(run_balance 2>&1 1>/dev/null)"; rc=$?
    if (( rc != 0 )); then
        contains "bad hook name '$bad_name' is refused" "not a plugin" "$err"
    else
        no "bad hook name '$bad_name' is refused" "exited 0: $err"
    fi
done

# Bad pool entries: relative, whitespace, colon (colon is the separator so a
# path containing one splits into two malformed entries -- either way it is
# refused).
config_dir="$(newdir)"
{
    printf 'CLAUDE_CREDENTIAL_POOL=relative-credentials.json\n'
    printf 'CLAUDE_HEADROOM_HOOK=fake\n'
} > "$config_dir/claude.env"
err="$(run_balance 2>&1 1>/dev/null)"; rc=$?
if (( rc != 0 )); then
    contains "relative pool entry is refused" "not an" "$err"
else
    no "relative pool entry is refused" "exited 0: $err"
fi

config_dir="$(newdir)"
{
    printf 'CLAUDE_CREDENTIAL_POOL=/tmp/has space/creds.json\n'
    printf 'CLAUDE_HEADROOM_HOOK=fake\n'
} > "$config_dir/claude.env"
err="$(run_balance 2>&1 1>/dev/null)"; rc=$?
if (( rc != 0 )); then
    contains "pool entry with whitespace is refused" "whitespace" "$err"
else
    no "pool entry with whitespace is refused" "exited 0: $err"
fi

config_dir="$(newdir)"
{
    printf 'CLAUDE_CREDENTIAL_POOL=/tmp/a.json::/tmp/b.json\n'
    printf 'CLAUDE_HEADROOM_HOOK=fake\n'
} > "$config_dir/claude.env"
err="$(run_balance 2>&1 1>/dev/null)"; rc=$?
if (( rc != 0 )); then
    contains "doubled ':' (empty pool entry) is refused" "empty entry" "$err"
else
    no "doubled ':' (empty pool entry) is refused" "exited 0: $err"
fi

printf '\n== happy path: hook choice is used ==\n'
config_dir="$(newdir)"
cred_a="$(fake_cred "$config_dir" a.json)"
cred_b="$(fake_cred "$config_dir" b.json)"
hook_dir="$(fake_hook happy 'printf "%s\n" "$2"')"
{
    printf 'CLAUDE_CREDENTIAL_POOL=%s:%s\n' "$cred_a" "$cred_b"
    printf 'CLAUDE_HEADROOM_HOOK=happy\n'
} > "$config_dir/claude.env"
out="$(PATH="$hook_dir:$PATH" run_balance)"; rc=$?
if (( rc == 0 )) && [[ "$out" == "$cred_b" ]]; then
    ok "happy path: hook's choice (second candidate) is printed"
else
    no "happy path: hook's choice (second candidate) is printed" "rc=$rc out='$out'"
fi

marker="$(newdir)/hook-invoked"
hook_dir2="$(fake_hook marker "touch $marker; printf '%s\n' \"\$1\"")"
config_dir="$(newdir)"
cred_a="$(fake_cred "$config_dir" a.json)"
{
    printf 'CLAUDE_CREDENTIAL_POOL=%s\n' "$cred_a"
    printf 'CLAUDE_HEADROOM_HOOK=marker\n'
} > "$config_dir/claude.env"
out="$(PATH="$hook_dir2:$PATH" run_balance)"; rc=$?
if [[ -f "$marker" ]]; then
    ok "happy path: the hook is actually invoked with the pool as argv"
else
    no "happy path: the hook is actually invoked with the pool as argv" "no marker file"
fi

printf '\n== exit-0 contract violations: each a hard error ==\n'

config_dir="$(newdir)"
cred_a="$(fake_cred "$config_dir" a.json)"
hook_empty="$(fake_hook empty 'true')"
{
    printf 'CLAUDE_CREDENTIAL_POOL=%s\n' "$cred_a"
    printf 'CLAUDE_HEADROOM_HOOK=empty\n'
} > "$config_dir/claude.env"
err="$(PATH="$hook_empty:$PATH" run_balance 2>&1 1>/dev/null)"; rc=$?
if (( rc != 0 )); then
    contains "empty stdout on exit 0 is a hard error" "printed nothing" "$err"
else
    no "empty stdout on exit 0 is a hard error" "exited 0: $err"
fi

config_dir="$(newdir)"
cred_a="$(fake_cred "$config_dir" a.json)"
cred_b="$(fake_cred "$config_dir" b.json)"
hook_two="$(fake_hook twolines 'printf "%s\n%s\n" "$1" "$2"')"
{
    printf 'CLAUDE_CREDENTIAL_POOL=%s:%s\n' "$cred_a" "$cred_b"
    printf 'CLAUDE_HEADROOM_HOOK=twolines\n'
} > "$config_dir/claude.env"
err="$(PATH="$hook_two:$PATH" run_balance 2>&1 1>/dev/null)"; rc=$?
if (( rc != 0 )); then
    contains "two lines on exit 0 is a hard error" "more than one line" "$err"
else
    no "two lines on exit 0 is a hard error" "exited 0: $err"
fi

config_dir="$(newdir)"
cred_a="$(fake_cred "$config_dir" a.json)"
hook_nonmember="$(fake_hook nonmember 'printf "%s\n" "/not/a/pool/member.json"')"
{
    printf 'CLAUDE_CREDENTIAL_POOL=%s\n' "$cred_a"
    printf 'CLAUDE_HEADROOM_HOOK=nonmember\n'
} > "$config_dir/claude.env"
err="$(PATH="$hook_nonmember:$PATH" run_balance 2>&1 1>/dev/null)"; rc=$?
if (( rc != 0 )); then
    contains "a non-member path on exit 0 is a hard error" "not one" "$err"
else
    no "a non-member path on exit 0 is a hard error" "exited 0: $err"
fi

printf '\n== exit 2: hard error naming the pin-override escape hatch ==\n'
config_dir="$(newdir)"
cred_a="$(fake_cred "$config_dir" a.json)"
hook_exit2="$(fake_hook noroute 'exit 2')"
{
    printf 'CLAUDE_CREDENTIAL_POOL=%s\n' "$cred_a"
    printf 'CLAUDE_HEADROOM_HOOK=noroute\n'
} > "$config_dir/claude.env"
err="$(PATH="$hook_exit2:$PATH" run_balance 2>&1 1>/dev/null)"; rc=$?
if (( rc != 0 )); then
    contains "exit 2 (no routable candidate) is a hard error" "no routable credential" "$err"
    contains "exit 2 names the postmaster wake failure cause" "headroom: no candidate" "$err"
    contains "exit 2's error names the --claude-credentials override" "--claude-credentials" "$err"
else
    no "exit 2 (no routable candidate) is a hard error" "exited 0: $err"
fi

printf '\n== exit 1 (or any other nonzero): warning, empty output, exit 0 ==\n'
config_dir="$(newdir)"
cred_a="$(fake_cred "$config_dir" a.json)"
hook_crash="$(fake_hook crash 'exit 1')"
{
    printf 'CLAUDE_CREDENTIAL_POOL=%s\n' "$cred_a"
    printf 'CLAUDE_HEADROOM_HOOK=crash\n'
} > "$config_dir/claude.env"
out="$(PATH="$hook_crash:$PATH" run_balance 2>/tmp/fs-balance-test-crash.err)"; rc=$?
crash_err="$(cat /tmp/fs-balance-test-crash.err)"
rm -f /tmp/fs-balance-test-crash.err
if (( rc == 0 )) && [[ -z "$out" ]]; then
    ok "hook crash (exit 1): exits 0 with empty stdout, falling through to default"
else
    no "hook crash (exit 1): exits 0 with empty stdout, falling through to default" "rc=$rc out='$out'"
fi
contains "hook crash (exit 1): warning names the hook and the exit code" "exited 1" "$crash_err"

printf '\n== hook resolution: PATH first, then beside the calling script dir ==\n'
config_dir="$(newdir)"
cred_a="$(fake_cred "$config_dir" a.json)"
beside_dir="$(newdir)"
cat > "$beside_dir/fork-sandbox-headroom-beside" <<'HOOK'
#!/usr/bin/env bash
printf '%s\n' "$1"
HOOK
chmod +x "$beside_dir/fork-sandbox-headroom-beside"
{
    printf 'CLAUDE_CREDENTIAL_POOL=%s\n' "$cred_a"
    printf 'CLAUDE_HEADROOM_HOOK=beside\n'
} > "$config_dir/claude.env"
out="$(fs_balance_claude_credential "$config_dir" "$beside_dir")"; rc=$?
if (( rc == 0 )) && [[ "$out" == "$cred_a" ]]; then
    ok "a hook not on PATH resolves beside the calling script's own dir"
else
    no "a hook not on PATH resolves beside the calling script's own dir" "rc=$rc out='$out'"
fi

printf '\n== an unresolvable hook name is a hard error ==\n'
config_dir="$(newdir)"
cred_a="$(fake_cred "$config_dir" a.json)"
{
    printf 'CLAUDE_CREDENTIAL_POOL=%s\n' "$cred_a"
    printf 'CLAUDE_HEADROOM_HOOK=does-not-exist-anywhere\n'
} > "$config_dir/claude.env"
err="$(fs_balance_claude_credential "$config_dir" "$(newdir)" 2>&1 1>/dev/null)"; rc=$?
if (( rc != 0 )); then
    contains "an unresolvable hook name is a hard error" "cannot find" "$err"
else
    no "an unresolvable hook name is a hard error" "exited 0: $err"
fi

printf '\n== cooldowns: which harness errors are usage limits ==\n'
# Every cooldown test below writes its state under a scratch XDG_STATE_HOME,
# never the operator's own.
export XDG_STATE_HOME
XDG_STATE_HOME="$(newdir)"
for msg in \
    "You've hit your 5-hour limit · resets 3:30am (America/Los_Angeles)" \
    "You've hit your weekly limit · resets Dec 7, 3pm (America/Los_Angeles)" \
    "You've hit your Opus limit" \
    "Claude AI usage limit reached|1796374800"; do
    if fs_claude_usage_limit_error "$msg"; then ok "a usage limit: $msg"; else no "a usage limit: $msg"; fi
done
for msg in "" "API Error: 401 OAuth token has expired" "API Error: 529 overloaded_error" \
    "Prompt is too long" "API Error: 429 Rate limit reached for requests"; do
    if fs_claude_usage_limit_error "$msg"; then no "not a usage limit: '$msg'"; else ok "not a usage limit: '$msg'"; fi
done
# A usage limit is never retried on the same credential: the leg-retry
# classifier already refuses it, and this pins that it keeps doing so.
if fs_leg_error_retryable claude "You've hit your 5-hour limit · resets 3:30am (America/Los_Angeles)"; then
    no "a usage-limit error is not retryable"
else
    ok "a usage-limit error is not retryable"
fi

printf '\n== cooldowns: the expiry is the next occurrence of the named reset ==\n'
# 2026-12-03T10:00:00Z is 02:00 in Los Angeles.
now=1796292000
expect_expiry() {
    local label="$1" want="$2" msg="$3" got
    got="$(fs_claude_cooldown_expiry "$now" "$msg" | cut -f2,3)"
    if [[ "$got" == "$want" ]]; then ok "$label"; else no "$label" "want '$want' got '$got'"; fi
}
expect_expiry "5-hour reset later today" $'2026-12-03T11:30:00Z\tparsed' \
    "You've hit your 5-hour limit · resets 3:30am (America/Los_Angeles)"
expect_expiry "a reset already past today is tomorrow's" $'2026-12-04T09:00:00Z\tparsed' \
    "You've hit your 5-hour limit · resets 1am (America/Los_Angeles)"
expect_expiry "a 24-hour clock reset parses" $'2026-12-03T16:00:00Z\tparsed' \
    "You've hit your limit · resets 17:00 (Europe/Berlin)"
expect_expiry "a weekly reset with a date parses" $'2026-12-07T23:00:00Z\tparsed' \
    "You've hit your weekly limit · resets Dec 7, 3pm (America/Los_Angeles)"
expect_expiry "a reset more than 7 days out is clamped" $'2026-12-10T10:00:00Z\tparsed' \
    "You've hit your weekly limit · resets Jan 2 at 9:15am (Europe/Berlin)"
expect_expiry "an epoch-stamped limit parses" $'2026-12-04T09:00:00Z\tparsed' \
    "Claude AI usage limit reached|1796374800"
expect_expiry "no reset at all is a 60-minute cooldown" $'2026-12-03T11:00:00Z\tfallback' \
    "You've hit your 5-hour limit"
expect_expiry "an unknown zone is a 60-minute cooldown" $'2026-12-03T11:00:00Z\tfallback' \
    "You've hit your 5-hour limit · resets 3:30am (Not/AZone)"

printf '\n== cooldowns: recording ==\n'
cd_file="$(fs_claude_cooldown_file)"
if [[ "$cd_file" == "$XDG_STATE_HOME/fork-sandbox/claude-cooldowns.json" ]]; then
    ok "the state file lives under XDG_STATE_HOME/fork-sandbox"
else
    no "the state file lives under XDG_STATE_HOME/fork-sandbox" "$cd_file"
fi
cd_dir="$(newdir)"
cd_a="$(fake_cred "$cd_dir" a.json)"
cd_b="$(fake_cred "$cd_dir" b.json)"
out="$(fs_claude_cooldown_record "$cd_a" "You've hit your 5-hour limit")"; rc=$?
cd_now="$(date +%s)"
until_a="$(jq -r --arg k "$cd_a" '.[$k].until' "$cd_file" 2>/dev/null)"
if (( rc == 0 )) && [[ "$until_a" =~ ^[0-9]+$ ]] \
    && (( until_a >= cd_now + 3590 && until_a <= cd_now + 3600 )); then
    ok "an unparseable reset records a 60-minute cooldown"
else
    no "an unparseable reset records a 60-minute cooldown" "rc=$rc out='$out' until='$until_a'"
fi
if [[ "$out" == "$until_a"$'\t'*Z ]]; then
    ok "record prints the expiry epoch and its ISO time"
else
    no "record prints the expiry epoch and its ISO time" "$out"
fi
contains "the triggering message is kept for humans" "hit your 5-hour limit" \
    "$(jq -r --arg k "$cd_a" '.[$k].message' "$cd_file")"
# The key is the canonical path, so a pool entry written with a '..' and
# the resolved path a run records are one entry.
fs_claude_cooldown_record "$cd_dir/sub/../b.json" \
    "You've hit your weekly limit · resets Dec 7, 3pm (America/Los_Angeles)" >/dev/null
if jq -e --arg k "$cd_b" 'has($k)' "$cd_file" >/dev/null 2>&1; then
    ok "a cooldown is keyed by the canonical credential path"
else
    no "a cooldown is keyed by the canonical credential path" "$(cat "$cd_file")"
fi
if jq -e --arg k "$cd_a" 'has($k)' "$cd_file" >/dev/null 2>&1; then
    ok "a second record keeps the first credential's live cooldown"
else
    no "a second record keeps the first credential's live cooldown" "$(cat "$cd_file")"
fi
# An empty credential (or the literal "default") is today's default file.
fs_claude_cooldown_record default "You've hit your 5-hour limit" >/dev/null
if jq -e --arg k "$HOME/.claude/.credentials.json" 'has($k)' "$cd_file" >/dev/null 2>&1 \
    || jq -e --arg k "$("$FS_REALPATH" -m "$HOME/.claude/.credentials.json")" 'has($k)' "$cd_file" >/dev/null 2>&1; then
    ok "the default credential is keyed by its file"
else
    no "the default credential is keyed by its file" "$(cat "$cd_file")"
fi

# A write prunes every expired entry.
jq --arg k "$cd_a" '.[$k].until = 1000' "$cd_file" > "$cd_file.t" && mv "$cd_file.t" "$cd_file"
fs_claude_cooldown_record "$cd_b" "You've hit your 5-hour limit" >/dev/null
if jq -e --arg k "$cd_a" 'has($k) | not' "$cd_file" >/dev/null 2>&1; then
    ok "a write prunes an expired cooldown"
else
    no "a write prunes an expired cooldown" "$(cat "$cd_file")"
fi

# The reset counts from the failure, not from the record: a k8s collect can
# run hours after the leg died. A failure two hours ago with a fallback
# (60-minute) cooldown has already expired -- nothing recorded, no warning.
cd_past=$(( $(date +%s) - 7200 ))
err="$(fs_claude_cooldown_record "$cd_a" "You've hit your 5-hour limit" "$cd_past" 2>&1 >/dev/null)"; rc=$?
if (( rc == 1 )) && [[ -z "$err" ]] && jq -e --arg k "$cd_a" 'has($k) | not' "$cd_file" >/dev/null 2>&1; then
    ok "a reset that passed since the failure records nothing, quietly"
else
    no "a reset that passed since the failure records nothing, quietly" "rc=$rc err='$err' $(cat "$cd_file")"
fi
# A failure 30 minutes ago: a 60-minute cooldown has 30 minutes left.
cd_past=$(( $(date +%s) - 1800 ))
fs_claude_cooldown_record "$cd_a" "You've hit your 5-hour limit" "$cd_past" >/dev/null
until_a="$(jq -r --arg k "$cd_a" '.[$k].until' "$cd_file" 2>/dev/null)"
if [[ "$until_a" == "$(( cd_past + 3600 ))" ]]; then
    ok "the expiry counts from the failure time given"
else
    no "the expiry counts from the failure time given" "until='$until_a' want=$(( cd_past + 3600 ))"
fi
# A parsed reset 30 minutes after a failure two hours ago has passed: it is
# not rolled forward a day.
cd_reset="$(python3 -c 'import datetime as d,sys; t=d.datetime.fromtimestamp(int(sys.argv[1]),d.timezone.utc); print(t.strftime("%-H:%M"))' "$(( $(date +%s) - 5400 ))")"
cd_past=$(( $(date +%s) - 7200 ))
cd_d="$(fake_cred "$cd_dir" d.json)"
fs_claude_cooldown_record "$cd_d" "You've hit your 5-hour limit · resets $cd_reset (UTC)" "$cd_past" >/dev/null; rc=$?
if (( rc == 1 )) && jq -e --arg k "$cd_d" 'has($k) | not' "$cd_file" >/dev/null 2>&1; then
    ok "a parsed reset that passed since the failure is not rolled to the next day"
else
    no "a parsed reset that passed since the failure is not rolled to the next day" "rc=$rc reset=$cd_reset $(cat "$cd_file")"
fi

# A corrupt file is a warning, never a failure, and the write replaces it.
printf 'not json{' > "$cd_file"
err="$(fs_claude_cooldown_record "$cd_a" "You've hit your 5-hour limit" 2>&1 >/dev/null)"; rc=$?
if (( rc == 0 )) && jq -e --arg k "$cd_a" 'has($k)' "$cd_file" >/dev/null 2>&1; then
    ok "recording over a corrupt state file succeeds"
else
    no "recording over a corrupt state file succeeds" "rc=$rc $(cat "$cd_file")"
fi
contains "a corrupt state file is warned about" "not a valid cooldown file" "$err"

# Concurrent writers serialize: 30 parallel records leave 30 entries and a
# valid file.
rm -f -- "$cd_file"
for i in $(seq 1 30); do
    fs_claude_cooldown_record "$cd_dir/c$i.json" "You've hit your 5-hour limit" >/dev/null 2>&1 &
done
wait
n="$(jq 'length' "$cd_file" 2>/dev/null)"
if [[ "$n" == 30 ]]; then
    ok "30 concurrent records all land in one valid file"
else
    no "30 concurrent records all land in one valid file" "length=$n"
fi
if compgen -G "$(dirname "$cd_file")/.claude-cooldowns.json.*" >/dev/null; then
    no "no temp file is left behind"
else
    ok "no temp file is left behind"
fi

# An unwritable state directory is a warning and exit 1, never fatal.
XDG_STATE_HOME=/dev/null/nope
err="$(fs_claude_cooldown_record "$cd_a" "You've hit your 5-hour limit" 2>&1 >/dev/null)"; rc=$?
if (( rc == 1 )); then
    contains "an unwritable state dir only warns" "was not recorded" "$err"
else
    no "an unwritable state dir only warns" "rc=$rc $err"
fi
XDG_STATE_HOME="$(newdir)"

printf '\n== cooldowns: the balancer drops cooled-down candidates ==\n'
XDG_STATE_HOME="$(newdir)"
cd_file="$(fs_claude_cooldown_file)"
config_dir="$(newdir)"
cred_a="$(fake_cred "$config_dir" a.json)"
cred_b="$(fake_cred "$config_dir" b.json)"
cred_c="$(fake_cred "$config_dir" c.json)"
args_file="$config_dir/hook-args"
hook_dir="$(fake_hook cdfilter "printf '%s\n' \"\$*\" >> '$args_file'; printf '%s\n' \"\$1\"")"
{
    printf 'CLAUDE_CREDENTIAL_POOL=%s:%s:%s\n' "$cred_a" "$cred_b" "$cred_c"
    printf 'CLAUDE_HEADROOM_HOOK=cdfilter\n'
} > "$config_dir/claude.env"
fs_claude_cooldown_record "$cred_b" "You've hit your 5-hour limit" >/dev/null
out="$(PATH="$hook_dir:$PATH" run_balance 2>"$config_dir/err")"; rc=$?
if (( rc == 0 )) && [[ "$(cat "$args_file")" == "$cred_a $cred_c" ]]; then
    ok "the hook gets the pool minus the cooled-down candidate, in pool order"
else
    no "the hook gets the pool minus the cooled-down candidate, in pool order" \
        "rc=$rc args='$(cat "$args_file" 2>/dev/null)' err=$(cat "$config_dir/err")"
fi
contains "the dropped candidate is named on stderr" "skipping $cred_b (cooling down until" \
    "$(cat "$config_dir/err")"

# Every candidate cooling down: the hook is never called, and the launch is
# refused with the exit-2-style error naming each expiry.
fs_claude_cooldown_record "$cred_a" "You've hit your 5-hour limit" >/dev/null
fs_claude_cooldown_record "$cred_c" "You've hit your weekly limit · resets Dec 7, 3pm (America/Los_Angeles)" >/dev/null
rm -f -- "$args_file"
err="$(PATH="$hook_dir:$PATH" run_balance 2>&1 1>/dev/null)"; rc=$?
if (( rc != 0 )) && [[ ! -e "$args_file" ]]; then
    ok "every candidate cooling down: refused, hook never called"
else
    no "every candidate cooling down: refused, hook never called" "rc=$rc err=$err"
fi
contains "the refusal is the hook's exit-2 error" "headroom: no candidate" "$err"
contains "the refusal names the --claude-credentials override" "--claude-credentials" "$err"
for c in "$cred_a" "$cred_b" "$cred_c"; do
    contains "the refusal names $(basename "$c")'s expiry" "$c (cooling down until 20" "$err"
done

# An expired cooldown no longer filters.
jq 'map_values(.until = 1000)' "$cd_file" > "$cd_file.t" && mv "$cd_file.t" "$cd_file"
rm -f -- "$args_file"
out="$(PATH="$hook_dir:$PATH" run_balance 2>/dev/null)"; rc=$?
if (( rc == 0 )) && [[ "$(cat "$args_file")" == "$cred_a $cred_b $cred_c" ]]; then
    ok "expired cooldowns no longer filter"
else
    no "expired cooldowns no longer filter" "rc=$rc args='$(cat "$args_file" 2>/dev/null)'"
fi

# A corrupt state file is a warning, never a refusal.
printf '[1,2' > "$cd_file"
rm -f -- "$args_file"
out="$(PATH="$hook_dir:$PATH" run_balance 2>"$config_dir/err")"; rc=$?
if (( rc == 0 )) && [[ "$out" == "$cred_a" ]] \
    && [[ "$(cat "$args_file")" == "$cred_a $cred_b $cred_c" ]]; then
    ok "a corrupt state file does not block the launch"
else
    no "a corrupt state file does not block the launch" "rc=$rc out=$out err=$(cat "$config_dir/err")"
fi
contains "a corrupt state file is warned about at launch" "not a valid cooldown file" \
    "$(cat "$config_dir/err")"

printf '\n== cooldowns: a pinned credential is warned about, never refused ==\n'
rm -f -- "$cd_file"
fs_claude_cooldown_record "$cred_a" "You've hit your 5-hour limit" >/dev/null
err="$(fs_claude_cooldown_warn_pinned "$cred_a" 2>&1)"; rc=$?
if (( rc == 0 )); then
    contains "a cooled-down pinned credential gets one warning line" \
        "Warning: Claude credential $cred_a (cooling down until" "$err"
    if [[ "$(printf '%s\n' "$err" | wc -l)" == 1 ]]; then ok "...exactly one line"; else no "...exactly one line" "$err"; fi
else
    no "a cooled-down pinned credential gets one warning line" "rc=$rc"
fi
err="$(fs_claude_cooldown_warn_pinned "$cred_b" 2>&1)"
if [[ -z "$err" ]]; then ok "a pinned credential with no cooldown prints nothing"; else no "a pinned credential with no cooldown prints nothing" "$err"; fi

printf '\n%d passed, %d failed\n' "$pass" "$fail"
(( fail == 0 ))
