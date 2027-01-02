#!/usr/bin/env bash
# lane-mail-watch-test.sh -- Exercise lane-mail-watch.sh's --wait mode: the
# one-shot blocking wake, alongside its unchanged --once streaming behavior.
#
# lane-mail.sh's mail root is a fixed constant on purpose (see its own
# header), so this never adds a root override. Instead a stub lane-mail.sh
# sits first on PATH: it serves TSV inbox lines from a file this test
# controls, and can be made to fail on demand via a countdown file, so the
# consecutive-failure behavior can be driven deterministically.
#
# Usage: tests/lane-mail-watch-test.sh

# shellcheck disable=SC2015  # A && ok || no: ok never fails
set -uo pipefail

repo_dir="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
watcher="$repo_dir/scripts/lane-mail-watch.sh"

pass=0
fail=0
ok() { printf '  ok    %s\n' "$1"; pass=$(( pass + 1 )); }
no() { printf '  FAIL  %s\n' "$1"; [[ -n "${2:-}" ]] && printf '        %s\n' "$2"; fail=$(( fail + 1 )); }

scratch="$(mktemp -d)"
# Registrations live in the fixed per-user registry (as in lane-mail-test.sh);
# this test only ever writes files named by its own invented session ids.
reg_dir="/tmp/claude-$(id -u)/lane-mail-lanes"
sid_base="watch-test-$$-$RANDOM"
cleanup() {
    rm -f -- "$reg_dir/$sid_base"-*
    rm -rf -- "$scratch"
}
trap cleanup EXIT

stub_bin="$scratch/bin"
mkdir -p "$stub_bin"
cat >"$stub_bin/lane-mail.sh" <<'STUB'
#!/usr/bin/env bash
# Test stub: serves TSV inbox lines from $INBOX_FILE. $FAIL_COUNTDOWN, if
# set to a positive integer, is decremented on every call and makes that
# call fail (nonzero exit, message on stderr) until it reaches zero.
# shellcheck disable=SC2015  # A && ok || no: ok never fails
set -uo pipefail
cmd="${1:-}"; shift || true
case "$cmd" in
    inbox)
        countdown_file="${FAIL_COUNTDOWN_FILE:-}"
        if [[ -n "$countdown_file" && -f "$countdown_file" ]]; then
            n="$(cat "$countdown_file")"
            if (( n > 0 )); then
                echo $(( n - 1 )) > "$countdown_file"
                echo "stub: simulated inbox failure" >&2
                exit 1
            fi
        fi
        [[ -n "${STDERR_NOISE:-}" ]] && printf '%s\n' "$STDERR_NOISE" >&2
        cat "${INBOX_FILE:?INBOX_FILE not set}" 2>/dev/null
        ;;
    *)
        exit 0
        ;;
esac
STUB
chmod +x "$stub_bin/lane-mail.sh"

# New env per case, so a background case from an earlier test can't leak
# state into a later one.
new_env() {
    local dir="$1"
    mkdir -p "$dir"
    : >"$dir/inbox.tsv"
    : >"$dir/countdown"
}

run_wait() {
    # run_wait <dir> [extra watcher args...]
    local dir="$1"; shift
    PATH="$stub_bin:$PATH" INBOX_FILE="$dir/inbox.tsv" FAIL_COUNTDOWN_FILE="$dir/countdown" \
        env -u CLAUDE_CODE_SESSION_ID -u ANTIGRAVITY_CONVERSATION_ID \
        timeout 10 "$watcher" testlane --interval 0.1 --wait "$@"
}

expect_line() {
    printf '[lane-mail] @testlane new: %s -- %s (id %s)\n' "$3" "$4" "$2"
}

echo "== immediate unread exits 0 with the lines =="
dir1="$scratch/case1"; new_env "$dir1"
printf 'm1\tt1\t0\t@sender\tSubject one\nm2\tt1\t1\t@sender\tSubject two\n' >"$dir1/inbox.tsv"
out1="$(run_wait "$dir1")"; rc1=$?
want1="$(expect_line x m1 @sender 'Subject one')"$'\n'"$(expect_line x m2 @sender 'Subject two')"
if (( rc1 == 0 )) && [[ "$out1" == "$want1" ]]; then
    ok "immediate unread: exits 0 with one line per message"
else
    no "immediate unread: exits 0 with one line per message" "rc=$rc1 out=$out1"
fi

echo "== an empty inbox that gets mail after ~0.5s exits 0 with it =="
dir2="$scratch/case2"; new_env "$dir2"
tmp_out2="$scratch/case2.out"
( run_wait "$dir2" >"$tmp_out2" 2>&1; echo $? >"$scratch/case2.rc" ) &
bg2=$!
sleep 0.5
printf 'm3\tt2\t0\t@other\tLate subject\n' >"$dir2/inbox.tsv"
wait "$bg2" 2>/dev/null
rc2="$(cat "$scratch/case2.rc")"
out2="$(cat "$tmp_out2")"
want2="$(expect_line x m3 @other 'Late subject')"
if (( rc2 == 0 )) && [[ "$out2" == "$want2" ]]; then
    ok "mail arriving later still wakes --wait and exits 0"
else
    no "mail arriving later still wakes --wait and exits 0" "rc=$rc2 out=$out2"
fi

echo "== 5 consecutive failures exit 1 =="
dir3="$scratch/case3"; new_env "$dir3"
echo 100 >"$dir3/countdown"
out3="$(run_wait "$dir3" 2>&1)"; rc3=$?
if (( rc3 == 1 )) && [[ "$out3" == *"inbox scan failed"* ]]; then
    ok "5 consecutive failures: exits 1 with the error line"
else
    no "5 consecutive failures: exits 1 with the error line" "rc=$rc3 out=$out3"
fi

echo "== 3 failures then mail exits 0 =="
dir4="$scratch/case4"; new_env "$dir4"
echo 3 >"$dir4/countdown"
printf 'm4\tt3\t0\t@third\tRecovered\n' >"$dir4/inbox.tsv"
out4="$(run_wait "$dir4" 2>&1)"; rc4=$?
want4="$(expect_line x m4 @third Recovered)"
if (( rc4 == 0 )) && [[ "$out4" == "$want4" ]]; then
    ok "3 failures under the limit then mail: exits 0 with the lines"
else
    no "3 failures under the limit then mail: exits 0 with the lines" "rc=$rc4 out=$out4"
fi

echo "== --wait --once is refused =="
dir5="$scratch/case5"; new_env "$dir5"
out5="$(PATH="$stub_bin:$PATH" INBOX_FILE="$dir5/inbox.tsv" FAIL_COUNTDOWN_FILE="$dir5/countdown" \
    timeout 10 "$watcher" testlane --wait --once 2>&1)"; rc5=$?
if (( rc5 == 2 )); then
    ok "--wait --once exits 2"
else
    no "--wait --once exits 2" "rc=$rc5 out=$out5"
fi

echo "== a bad lane name exits 2 =="
dir6="$scratch/case6"; new_env "$dir6"
out6="$(PATH="$stub_bin:$PATH" INBOX_FILE="$dir6/inbox.tsv" FAIL_COUNTDOWN_FILE="$dir6/countdown" \
    timeout 10 "$watcher" "Not A Lane" --wait 2>&1)"; rc6=$?
if (( rc6 == 2 )); then
    ok "a bad lane name exits 2"
else
    no "a bad lane name exits 2" "rc=$rc6 out=$out6"
fi

echo "== --once streaming output is unchanged =="
dir7="$scratch/case7"; new_env "$dir7"
printf 'm5\tt4\t0\t@fourth\tStreamed\n' >"$dir7/inbox.tsv"
out7="$(PATH="$stub_bin:$PATH" INBOX_FILE="$dir7/inbox.tsv" FAIL_COUNTDOWN_FILE="$dir7/countdown" \
    timeout 10 "$watcher" testlane --once 2>&1)"; rc7=$?
want7="$(expect_line x m5 @fourth Streamed)"
if (( rc7 == 0 )) && [[ "$out7" == "$want7" ]]; then
    ok "--once streaming output is unchanged"
else
    no "--once streaming output is unchanged" "rc=$rc7 out=$out7"
fi

noise=$'shell-init: error retrieving current directory: getcwd: cannot access parent directories\tNo such file or directory'

echo "== stderr from a successful scan is not parsed as mail (--wait) =="
dir8="$scratch/case8"; new_env "$dir8"
printf 'm6\tt5\t0\t@fifth\tReal mail\n' >"$dir8/inbox.tsv"
out8="$(STDERR_NOISE="$noise" run_wait "$dir8" 2>/dev/null)"; rc8=$?
want8="$(expect_line x m6 @fifth 'Real mail')"
if (( rc8 == 0 )) && [[ "$out8" == "$want8" ]]; then
    ok "--wait: stderr noise on a successful scan prints no mail line"
else
    no "--wait: stderr noise on a successful scan prints no mail line" "rc=$rc8 out=$out8"
fi

echo "== stderr from a successful scan with an empty inbox does not wake --wait =="
dir9="$scratch/case9"; new_env "$dir9"
PATH="$stub_bin:$PATH" INBOX_FILE="$dir9/inbox.tsv" FAIL_COUNTDOWN_FILE="$dir9/countdown" STDERR_NOISE="$noise" \
    timeout 1 "$watcher" testlane --interval 0.1 --wait >"$scratch/case9.out" 2>/dev/null; rc9=$?
out9="$(cat "$scratch/case9.out")"
if (( rc9 == 124 )) && [[ -z "$out9" ]]; then
    ok "--wait: stderr noise alone keeps waiting"
else
    no "--wait: stderr noise alone keeps waiting" "rc=$rc9 out=$out9"
fi

echo "== stderr from a successful scan is not parsed as mail (--once) =="
dir10="$scratch/case10"; new_env "$dir10"
out10="$(PATH="$stub_bin:$PATH" INBOX_FILE="$dir10/inbox.tsv" FAIL_COUNTDOWN_FILE="$dir10/countdown" STDERR_NOISE="$noise" \
    timeout 10 "$watcher" testlane --once 2>/dev/null)"; rc10=$?
if (( rc10 == 0 )) && [[ -z "$out10" ]]; then
    ok "--once: stderr noise on a successful scan prints nothing"
else
    no "--once: stderr noise on a successful scan prints nothing" "rc=$rc10 out=$out10"
fi

echo "== a failed scan reports the stderr text (--once) =="
dir11="$scratch/case11"; new_env "$dir11"
echo 1 >"$dir11/countdown"
out11="$(PATH="$stub_bin:$PATH" INBOX_FILE="$dir11/inbox.tsv" FAIL_COUNTDOWN_FILE="$dir11/countdown" \
    timeout 10 "$watcher" testlane --once 2>/dev/null)"; rc11=$?
if (( rc11 == 0 )) && [[ "$out11" == "[lane-mail] @testlane: inbox scan failed: stub: simulated inbox failure" ]]; then
    ok "--once: a failed scan prints one error line with the stderr text"
else
    no "--once: a failed scan prints one error line with the stderr text" "rc=$rc11 out=$out11"
fi

echo "== an owned watcher exits 3 once its session unregisters =="
mkdir -p "$reg_dir"
# run_owned <dir> <sid> [timeout]: --wait as session <sid>; output and rc to files.
run_owned() {
    local dir="$1" sid="$2" t="${3:-10}"
    PATH="$stub_bin:$PATH" INBOX_FILE="$dir/inbox.tsv" FAIL_COUNTDOWN_FILE="$dir/countdown" \
        env -u ANTIGRAVITY_CONVERSATION_ID CLAUDE_CODE_SESSION_ID="$sid" \
        timeout "$t" "$watcher" testlane --interval 0.1 --wait >"$dir/out" 2>&1
    echo $? >"$dir/rc"
}
dir12="$scratch/case12"; new_env "$dir12"
sid12="$sid_base-a"
printf 'testlane\n' >"$reg_dir/$sid12"
run_owned "$dir12" "$sid12" &
bg12=$!
sleep 0.5
if [[ ! -s "$dir12/rc" ]]; then
    ok "owned: keeps waiting while the session holds the lane"
else
    no "owned: keeps waiting while the session holds the lane" "rc=$(cat "$dir12/rc") out=$(cat "$dir12/out")"
fi
rm -f -- "$reg_dir/$sid12"
wait "$bg12" 2>/dev/null
rc12="$(cat "$dir12/rc")"; out12="$(cat "$dir12/out")"
if (( rc12 == 3 )) && [[ "$out12" == *"no longer holds @testlane"* && "$out12" == *"do not relaunch"* ]] \
    && [[ "$(wc -l <"$dir12/out")" == 1 ]]; then
    ok "owned: exits 3 with one line after the session unregisters"
else
    no "owned: exits 3 with one line after the session unregisters" "rc=$rc12 out=$out12"
fi

echo "== an owned watcher exits 3 once its session moves to another lane =="
dir13="$scratch/case13"; new_env "$dir13"
sid13="$sid_base-b"
printf 'testlane\nowner_pid=1\n' >"$reg_dir/$sid13"
run_owned "$dir13" "$sid13" &
bg13=$!
sleep 0.5
printf 'otherlane\n' >"$reg_dir/$sid13.new" && mv -f -- "$reg_dir/$sid13.new" "$reg_dir/$sid13"
wait "$bg13" 2>/dev/null
rc13="$(cat "$dir13/rc")"
(( rc13 == 3 )) && ok "owned: a registration naming another lane exits 3" \
    || no "owned: a registration naming another lane exits 3" "rc=$rc13 out=$(cat "$dir13/out")"

echo "== unread mail beats the exit =="
dir14="$scratch/case14"; new_env "$dir14"
sid14="$sid_base-c"
printf 'testlane\n' >"$reg_dir/$sid14"
# The watcher sees the registration at startup, then both at once: mail
# unread and the registration gone.
run_owned "$dir14" "$sid14" &
bg14=$!
sleep 0.5
printf 'm7\tt6\t0\t@sixth\tFor the lane\n' >"$dir14/inbox.tsv.new"
rm -f -- "$reg_dir/$sid14"; mv -f -- "$dir14/inbox.tsv.new" "$dir14/inbox.tsv"
wait "$bg14" 2>/dev/null
rc14="$(cat "$dir14/rc")"; out14="$(cat "$dir14/out")"
if (( rc14 == 0 )) && [[ "$(head -n 1 "$dir14/out")" == "$(expect_line x m7 @sixth 'For the lane')" ]]; then
    ok "owned: unread mail is printed and exits 0, not 3"
else
    no "owned: unread mail is printed and exits 0, not 3" "rc=$rc14 out=$out14"
fi
# The mail is the successor's now: without a word saying so, the old
# session would relaunch --wait, unowned, and watch the lane for good.
if [[ "$(wc -l <"$dir14/out")" == 2 ]] \
    && [[ "$(tail -n 1 "$dir14/out")" == *"no longer holds @testlane"*"do not relaunch"* ]]; then
    ok "owned: mail after unregister ends with a no-longer-holds line"
else
    no "owned: mail after unregister ends with a no-longer-holds line" "out=$out14"
fi
dir14b="$scratch/case14b"; new_env "$dir14b"
printf 'm8\tt7\t0\t@seventh\tAlready here\n' >"$dir14b/inbox.tsv"
sid14b="$sid_base-d"
printf 'testlane\n' >"$reg_dir/$sid14b"
run_owned "$dir14b" "$sid14b"
rc14b="$(cat "$dir14b/rc")"
# Still registered: the mail is this session's, so no extra line.
(( rc14b == 0 )) && [[ "$(cat "$dir14b/out")" == "$(expect_line x m8 @seventh 'Already here')" ]] \
    && ok "owned: mail unread at launch exits 0 as before, with no extra line" \
    || no "owned: mail unread at launch exits 0 as before, with no extra line" "rc=$rc14b out=$(cat "$dir14b/out")"
rm -f -- "$reg_dir/$sid14b"

echo "== an unowned watcher ignores registrations =="
# Registered to another lane at startup: never owned, so later changes
# to that registration (even removing it) do not end the wait.
dir15="$scratch/case15"; new_env "$dir15"
sid15="$sid_base-e"
printf 'otherlane\n' >"$reg_dir/$sid15"
run_owned "$dir15" "$sid15" 2 &
bg15=$!
sleep 0.5
rm -f -- "$reg_dir/$sid15"
wait "$bg15" 2>/dev/null
rc15="$(cat "$dir15/rc")"
(( rc15 == 124 )) && [[ ! -s "$dir15/out" ]] && ok "unowned (other lane at startup): keeps waiting" \
    || no "unowned (other lane at startup): keeps waiting" "rc=$rc15 out=$(cat "$dir15/out")"
# Not registered at all at startup: a registration appearing then vanishing
# is ignored too.
dir16="$scratch/case16"; new_env "$dir16"
sid16="$sid_base-f"
run_owned "$dir16" "$sid16" 2 &
bg16=$!
sleep 0.5
printf 'testlane\n' >"$reg_dir/$sid16"; sleep 0.3; rm -f -- "$reg_dir/$sid16"
wait "$bg16" 2>/dev/null
rc16="$(cat "$dir16/rc")"
(( rc16 == 124 )) && ok "unowned (unregistered at startup): keeps waiting" \
    || no "unowned (unregistered at startup): keeps waiting" "rc=$rc16 out=$(cat "$dir16/out")"
# No session id at all (an operator's terminal).
dir17="$scratch/case17"; new_env "$dir17"
PATH="$stub_bin:$PATH" INBOX_FILE="$dir17/inbox.tsv" FAIL_COUNTDOWN_FILE="$dir17/countdown" \
    env -u CLAUDE_CODE_SESSION_ID -u ANTIGRAVITY_CONVERSATION_ID \
    timeout 1 "$watcher" testlane --interval 0.1 --wait >/dev/null 2>&1; rc17=$?
(( rc17 == 124 )) && ok "unowned (no session id): keeps waiting" \
    || no "unowned (no session id): keeps waiting" "rc=$rc17"

echo "== an unreadable registration is not gone =="
dir18="$scratch/case18"; new_env "$dir18"
sid18="$sid_base-g"
printf 'testlane\n' >"$reg_dir/$sid18"
run_owned "$dir18" "$sid18" 2 &
bg18=$!
sleep 0.5
chmod 000 "$reg_dir/$sid18"
wait "$bg18" 2>/dev/null
rc18="$(cat "$dir18/rc")"
if [[ -r "$reg_dir/$sid18" ]]; then
    ok "unreadable registration: skipped (running as root, files stay readable)"
else
    (( rc18 == 124 )) && ok "owned: an unreadable registration keeps waiting" \
        || no "owned: an unreadable registration keeps waiting" "rc=$rc18 out=$(cat "$dir18/out")"
fi
rm -f -- "$reg_dir/$sid18"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
(( fail == 0 ))
