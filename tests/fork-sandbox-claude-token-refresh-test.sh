#!/usr/bin/env bash
# fork-sandbox-claude-token-refresh-test.sh -- the host-side OAuth-refresh machinery
#
# Usage: tests/fork-sandbox-claude-token-refresh-test.sh
#
# Covers three pieces added for the "sandboxed step dies on a revoked
# access token" problem, all driven by a single stub `claude` executable
# that speaks just enough of the real contract (see the stub itself, below,
# and fork-sandbox-claude-token-probe's own header) to exercise each path:
#
#   - fs_claude_refresh_if_needed (fork-sandbox-lib.sh): the host-side early
#     refresh, its locking, and its validation of what came back.
#   - fork-sandbox-claude-token-probe and fs_claude_token_contract_check: the
#     contract probe's five checks, and the marker-caching wrapper around it.
#   - claude-sandboxed's live-sync loop: driven end to end through a stub
#     FORK_SANDBOX_BACKEND=test backend, exactly as
#     tests/claude-sandboxed-credentials-test.sh drives the rest of
#     claude-sandboxed offline.
#
# Never touches the real `claude`, the real `~/.claude`, or the real
# /var/tmp/claude-scratch/forks/.claude-token-contract cache -- every
# credential is a fixture under a temp HOME or temp work dir, and every
# contract-cache lookup is pointed at FS_CLAUDE_TOKEN_CONTRACT_DIR overrides
# private to this run. fs_claude_refresh_if_needed's own scratch dir is the
# one exception: it is hardcoded (by design -- see fork-sandbox-lib.sh) under
# /var/tmp/claude-scratch/forks/claude-fork-token-refresh.*, exactly like
# every other scratch dir this repo's machinery creates there, and this
# suite checks it is removed again on every path.

set -uo pipefail

repo_dir="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
pass=0; fail=0; tmpdirs=()
cleanup() { local d; for d in "${tmpdirs[@]-}"; do [[ -n "$d" && -d "$d" ]] && rm -rf -- "$d"; done; }
trap cleanup EXIT
ok() { printf '  ok    %s\n' "$1"; pass=$((pass + 1)); }
no() { printf '  FAIL  %s\n' "$1"; [[ -n "${2:-}" ]] && printf '        %s\n' "$2"; fail=$((fail + 1)); }

# shellcheck source-path=SCRIPTDIR/../scripts
# shellcheck source=../scripts/fork-sandbox-lib.sh
# shellcheck disable=SC1091
source "$repo_dir/scripts/fork-sandbox-lib.sh"
fs_require_gnu_tools || exit 1

work="$(mktemp -d)"; tmpdirs+=("$work")

write_cred() {
    # write_cred PATH MINUTES-FROM-NOW [MCPOAUTH-JSON]
    local path="$1" mins="$2" mcp="${3:-}" ms
    ms=$(( ($(date +%s) + mins * 60) * 1000 ))
    if [[ -n "$mcp" ]]; then
        jq -n --arg at "orig-access-token" --arg rt "orig-refresh-token" --argjson exp "$ms" --argjson mcp "$mcp" \
            '{claudeAiOauth: {accessToken: $at, refreshToken: $rt, expiresAt: $exp, scopes: ["user:inference"]}, mcpOAuth: $mcp}' \
            > "$path"
    else
        jq -n --arg at "orig-access-token" --arg rt "orig-refresh-token" --argjson exp "$ms" \
            '{claudeAiOauth: {accessToken: $at, refreshToken: $rt, expiresAt: $exp, scopes: ["user:inference"]}}' \
            > "$path"
    fi
}

count_refresh_scratch_dirs() {
    compgen -G '/var/tmp/claude-scratch/forks/claude-fork-token-refresh.*' 2>/dev/null | wc -l | tr -d ' '
}

# ---- the stub claude -------------------------------------------------------
#
# One executable, two personalities, picked by which env vars the caller
# sets:
#   - STUB_MODE=success|blank|failexit|noop|sleep|hang -- a simple,
#     unconditional refresh outcome, for fs_claude_refresh_if_needed's own
#     tests, which only ever invoke it as `claude mcp list`. `sleep` (for
#     STUB_SLEEP_SECS, default 20s) never returns on its own within a test's
#     timescale, so a SIGTERM sent to the caller while it is still running
#     exercises the interrupted-refresh path below; it exits
#     STUB_SLEEP_EXIT (default 0) when it is done. `hang` is a claude that
#     outlives SIGTERM: it ignores it and keeps running for STUB_HANG_SECS
#     (default 120s), appending its PID to STUB_HANG_PIDFILE so a test can
#     always kill it in the end.
#   - PROBE_BREAK_CHECK=<name>, or neither set -- a small, faithful model of
#     claude's real OAuth-refresh contract (startup refresh on an expired
#     token, the 401 handler's forced refresh, honouring a live lock,
#     breaking a stale one), for fork-sandbox-claude-token-probe's own
#     tests. Left unset, every check should pass; set to the name of one of
#     the probe's checks, it deliberately violates exactly that one
#     behaviour so the corresponding check can be seen to fail and name
#     itself.
# Every invocation is recorded to $STUB_CALL_LOG when that is set, so tests
# can assert "the stub was/was not called" without caring what it did.
stub="$work/claude-stub"
cat > "$stub" <<'STUB'
#!/usr/bin/env bash
# fake claude for fork-sandbox-claude-token-refresh-test.sh. Speaks enough
# of the real claude's contract for fork-sandbox-claude-token-probe's
# checks to exercise, including the two marker strings its check 5 greps
# for: tengu_oauth_401_recovered_from_keychain and .oauth_refresh.lock.
set -uo pipefail

if [[ -n "${STUB_CALL_LOG:-}" ]]; then
    printf '%s\n' "$*" >> "$STUB_CALL_LOG"
fi

if [[ "${1:-}" == --version ]]; then
    printf '%s\n' "${STUB_VERSION:-9.9.9-test-stub}"
    exit 0
fi

cred="${CLAUDE_CONFIG_DIR:-}/.credentials.json"
[[ -f "$cred" ]] || exit 0

lock1="${CLAUDE_CONFIG_DIR:-}/.oauth_refresh.lock"
lock2="$(cd "${CLAUDE_CONFIG_DIR:-.}" && pwd -P).lock"

lock_live() {
    local d="$1" mtime age
    [[ -d "$d" ]] || return 1
    if [[ "${PROBE_BREAK_CHECK:-}" == stale_lock ]]; then
        return 0
    fi
    mtime="$(stat -c %Y "$d" 2>/dev/null)" || return 1
    age=$(( $(date +%s) - mtime ))
    (( age < 60 ))
}

break_stale_locks() {
    local d
    for d in "$lock1" "$lock2"; do
        [[ -d "$d" ]] || continue
        lock_live "$d" && continue
        rmdir "$d" 2>/dev/null || true
    done
}

any_lock_blocks() {
    [[ "${PROBE_BREAK_CHECK:-}" == lock_live ]] && return 1
    lock_live "$lock1" && return 0
    lock_live "$lock2" && return 0
    return 1
}

blank() {
    jq '.claudeAiOauth.accessToken = "" | .claudeAiOauth.refreshToken = ""' "$cred" > "$cred.tmp" 2>/dev/null \
        && mv "$cred.tmp" "$cred"
}

succeed() {
    jq --arg at "stub-new-access-$$-$RANDOM" --arg rt "stub-new-refresh-$$-$RANDOM" \
        --argjson exp "$(( ($(date +%s) + 28800) * 1000 ))" \
        '.claudeAiOauth.accessToken = $at | .claudeAiOauth.refreshToken = $rt | .claudeAiOauth.expiresAt = $exp' \
        "$cred" > "$cred.tmp" 2>/dev/null && mv "$cred.tmp" "$cred"
}

if [[ -n "${STUB_MODE:-}" ]]; then
    case "$STUB_MODE" in
        success) succeed ;;
        blank) blank ;;
        failexit) exit 1 ;;
        noop) : ;;
        hang)
            [[ -n "${STUB_HANG_PIDFILE:-}" ]] && printf '%s\n' "$$" >> "$STUB_HANG_PIDFILE"
            trap '' TERM
            hang_end=$(( SECONDS + ${STUB_HANG_SECS:-120} ))
            while (( SECONDS < hang_end )); do sleep 1; done
            ;;
        sleep)
            sleep "${STUB_SLEEP_SECS:-20}"
            [[ -n "${STUB_SLEEP_THEN_SUCCEED:-}" ]] && succeed
            exit "${STUB_SLEEP_EXIT:-0}"
            ;;
    esac
    exit 0
fi

break_stale_locks

case "${1:-}" in
    mcp)
        [[ "${PROBE_BREAK_CHECK:-}" == startup_refresh ]] && exit 0
        expires_at="$(jq -r '.claudeAiOauth.expiresAt // 0' "$cred" 2>/dev/null)"
        now_ms=$(( $(date +%s) * 1000 ))
        (( expires_at > now_ms )) && exit 0
        any_lock_blocks && exit 0
        blank
        ;;
    -p)
        [[ "${PROBE_BREAK_CHECK:-}" == handler_401 ]] && exit 1
        rt="$(jq -r '.claudeAiOauth.refreshToken // ""' "$cred" 2>/dev/null)"
        [[ -z "$rt" ]] && exit 1
        any_lock_blocks && exit 1
        blank
        ;;
esac
exit 0
STUB
chmod +x "$stub"

nomarkers_stub="$work/claude-stub-nomarkers"
cat > "$nomarkers_stub" <<'STUB'
#!/usr/bin/env bash
[[ "${1:-}" == --version ]] && printf 'nomarkers-stub\n'
exit 0
STUB
chmod +x "$nomarkers_stub"

echo '=== fs_claude_refresh_if_needed ==='

printf '\n== plenty of time left: no-op, no lock, stub not called ==\n'
plenty_cred="$work/plenty-credentials.json"
write_cred "$plenty_cred" 150
: > "$work/plenty-call-log"
before_scratch="$(count_refresh_scratch_dirs)"
STUB_CALL_LOG="$work/plenty-call-log" fs_claude_refresh_if_needed "$plenty_cred" "$stub"
if [[ ! -s "$work/plenty-call-log" ]]; then
    ok "the stub is not called when at least 120m remain"
else
    no "the stub is not called when at least 120m remain" "$(cat "$work/plenty-call-log")"
fi
if [[ ! -d "$work/.oauth_refresh.lock" ]]; then
    ok "no lock dir is created when at least 120m remain"
else
    no "no lock dir is created when at least 120m remain" "$work/.oauth_refresh.lock exists"
fi
after_scratch="$(count_refresh_scratch_dirs)"
if [[ "$after_scratch" == "$before_scratch" ]]; then
    ok "no refresh scratch dir is created when at least 120m remain"
else
    no "no refresh scratch dir is created when at least 120m remain" "count went from $before_scratch to $after_scratch"
fi

printf '\n== under 120m: a successful refresh updates the real file and preserves mcpOAuth ==\n'
due_cred="$work/due-credentials.json"
write_cred "$due_cred" 30 '{"someserver":{"accessToken":"keep-me"}}'
before_scratch="$(count_refresh_scratch_dirs)"
STUB_MODE=success fs_claude_refresh_if_needed "$due_cred" "$stub"
after_scratch="$(count_refresh_scratch_dirs)"
new_at="$(jq -r '.claudeAiOauth.accessToken' "$due_cred" 2>/dev/null)"
if [[ "$new_at" == stub-new-access-* ]]; then
    ok "a successful refresh replaces the access token"
else
    no "a successful refresh replaces the access token" "accessToken is '$new_at'"
fi
mcp_kept="$(jq -r '.mcpOAuth.someserver.accessToken // ""' "$due_cred" 2>/dev/null)"
if [[ "$mcp_kept" == "keep-me" ]]; then
    ok "a successful refresh preserves other top-level keys (mcpOAuth)"
else
    no "a successful refresh preserves other top-level keys (mcpOAuth)" "mcpOAuth.someserver.accessToken is '$mcp_kept'"
fi
mode="$(stat -c %a "$due_cred" 2>/dev/null)"
if [[ "$mode" == 600 ]]; then
    ok "the refreshed file is mode 600"
else
    no "the refreshed file is mode 600" "mode is $mode"
fi
if [[ ! -d "$work/.oauth_refresh.lock" && ! -d "$(realpath -m "$work").lock" ]]; then
    ok "both lock dirs are gone after a successful refresh"
else
    no "both lock dirs are gone after a successful refresh" "a lock dir is still present"
fi
if [[ "$after_scratch" == "$before_scratch" ]]; then
    ok "the refresh scratch dir is gone after a successful refresh"
else
    no "the refresh scratch dir is gone after a successful refresh" "count went from $before_scratch to $after_scratch"
fi

printf '\n== a symlinked credential: the refresh writes through to the target and keeps the link ==\n'
# A watched credential may be a symlink on purpose (a mounted Secret's
# credentials.json -> ..data/credentials.json). The merge must land in the
# file it points at, not replace the link with a regular file, and the
# locks must be the target directory's, where claude itself takes them.
link_dir="$work/link-alias"; target_dir="$work/link-target"
mkdir -p "$link_dir" "$target_dir"
write_cred "$target_dir/credentials.json" 30
ln -s ../link-target/credentials.json "$link_dir/credentials.json"
STUB_MODE=success fs_claude_refresh_if_needed "$link_dir/credentials.json" "$stub"
if [[ -L "$link_dir/credentials.json" ]]; then
    ok "a refresh through a symlinked credential leaves the symlink in place"
else
    no "a refresh through a symlinked credential leaves the symlink in place" "$(ls -l "$link_dir")"
fi
link_at="$(jq -r '.claudeAiOauth.accessToken' "$target_dir/credentials.json" 2>/dev/null)"
if [[ "$link_at" == stub-new-access-* ]]; then
    ok "a refresh through a symlinked credential updates the file it points at"
else
    no "a refresh through a symlinked credential updates the file it points at" "accessToken is '$link_at'"
fi
if ! compgen -G "$link_dir/.credentials.json.*" >/dev/null \
    && [[ ! -d "$link_dir/.oauth_refresh.lock" && ! -d "$target_dir/.oauth_refresh.lock" \
        && ! -d "$(realpath -m "$target_dir").lock" ]]; then
    ok "a refresh through a symlinked credential leaves no temp file or lock behind"
else
    no "a refresh through a symlinked credential leaves no temp file or lock behind" "$(ls -a "$link_dir" "$target_dir")"
fi

printf '\n== a symlinked credential: an interrupted refresh releases the target'"'"'s locks ==\n'
# The keeper's EXIT trap names locks derived from the link's directory; the
# call itself locked the target's, and the cleanup must release those.
ilink_dir="$work/ilink-alias"; itarget_dir="$work/ilink-target"
mkdir -p "$ilink_dir" "$itarget_dir"
write_cred "$itarget_dir/credentials.json" 10
ln -s ../ilink-target/credentials.json "$ilink_dir/credentials.json"
(
    trap '_fs_claude_refresh_emergency_cleanup "$ilink_dir/.oauth_refresh.lock" "$(realpath -m "$ilink_dir").lock"' EXIT
    STUB_MODE=sleep STUB_SLEEP_SECS=4 STUB_SLEEP_THEN_SUCCEED=1 \
        fs_claude_refresh_if_needed "$ilink_dir/credentials.json" "$stub"
) &
ilink_pid=$!
sleep 2
kill -TERM "$ilink_pid" 2>/dev/null
wait "$ilink_pid" 2>/dev/null
ilink_at="$(jq -r '.claudeAiOauth.accessToken' "$itarget_dir/credentials.json" 2>/dev/null)"
if [[ -L "$ilink_dir/credentials.json" && "$ilink_at" == stub-new-access-* ]]; then
    ok "an interrupted refresh through a symlink merges into the target and keeps the link"
else
    no "an interrupted refresh through a symlink merges into the target and keeps the link" "accessToken '$ilink_at'; $(ls -l "$ilink_dir")"
fi
if [[ ! -d "$itarget_dir/.oauth_refresh.lock" && ! -d "$(realpath -m "$itarget_dir").lock" ]]; then
    ok "an interrupted refresh through a symlink releases the target directory's locks"
else
    no "an interrupted refresh through a symlink releases the target directory's locks" "a lock dir is still present"
    rmdir "$itarget_dir/.oauth_refresh.lock" "$(realpath -m "$itarget_dir").lock" 2>/dev/null || true
fi

printf '\n== re-check under the lock: a concurrent refresh wins the race, so the stub is never called ==\n'
race_cred="$work/race-credentials.json"
write_cred "$race_cred" 20
race_dir="$(dirname "$race_cred")"
race_lock1="$race_dir/.oauth_refresh.lock"
: > "$work/race-call-log"
(
    mkdir "$race_lock1"
    sleep 1.5
    tmp="$(mktemp "$race_dir/race-credentials.json.XXXXXX")"
    jq --argjson exp "$(( ($(date +%s) + 9000) * 1000 ))" '.claudeAiOauth.expiresAt = $exp' "$race_cred" > "$tmp"
    mv "$tmp" "$race_cred"
    rmdir "$race_lock1"
) &
race_bg=$!
FS_CLAUDE_REFRESH_LOCK_BUDGET_SEC=10 STUB_CALL_LOG="$work/race-call-log" \
    fs_claude_refresh_if_needed "$race_cred" "$stub"
wait "$race_bg"
if [[ ! -s "$work/race-call-log" ]]; then
    ok "the stub is not called when another process refreshed while we waited for the lock"
else
    no "the stub is not called when another process refreshed while we waited for the lock" "$(cat "$work/race-call-log")"
fi

printf '\n== a live lock held past the wait budget: a warning, and the file is untouched ==\n'
held_cred="$work/held-credentials.json"
write_cred "$held_cred" 10
held_dir="$(dirname "$held_cred")"
mkdir "$held_dir/.oauth_refresh.lock"
before_bytes="$(cat "$held_cred")"
held_out="$(FS_CLAUDE_REFRESH_LOCK_BUDGET_SEC=2 fs_claude_refresh_if_needed "$held_cred" "$stub" 2>&1)"
after_bytes="$(cat "$held_cred")"
if [[ "$held_out" == *"could not acquire"* ]]; then
    ok "a live lock held past budget prints a warning"
else
    no "a live lock held past budget prints a warning" "$held_out"
fi
if [[ "$before_bytes" == "$after_bytes" ]]; then
    ok "a live lock held past budget leaves the file untouched"
else
    no "a live lock held past budget leaves the file untouched" "file content changed"
fi
rmdir "$held_dir/.oauth_refresh.lock" 2>/dev/null || true

printf '\n== a stale lock (mtime 60s+) is broken, and the refresh proceeds ==\n'
stale_cred="$work/stale-credentials.json"
write_cred "$stale_cred" 10
stale_dir="$(dirname "$stale_cred")"
mkdir "$stale_dir/.oauth_refresh.lock"
touch -d '61 seconds ago' "$stale_dir/.oauth_refresh.lock"
STUB_MODE=success fs_claude_refresh_if_needed "$stale_cred" "$stub"
stale_at="$(jq -r '.claudeAiOauth.accessToken' "$stale_cred" 2>/dev/null)"
if [[ "$stale_at" == stub-new-access-* ]]; then
    ok "a stale (61s+) lock is broken and the refresh proceeds"
else
    no "a stale (61s+) lock is broken and the refresh proceeds" "accessToken is '$stale_at'"
fi
if [[ ! -d "$stale_dir/.oauth_refresh.lock" ]]; then
    ok "the broken stale lock is gone afterwards"
else
    no "the broken stale lock is gone afterwards" "$stale_dir/.oauth_refresh.lock still exists"
fi

printf '\n== a failing second mktemp does not leak the scratch dir or lock dirs, and does not abort the caller ==\n'
# A PATH-shadowing wrapper, real mktemp underneath: delegates every call
# except the SECOND mktemp inside _fs_claude_do_refresh (the one staging the
# merged real file next to the credential -- fork-sandbox-lib.sh, the
# `mktemp "$dir/.credentials.json.XXXXXX"` line), which it fails outright.
# The first mktemp (the -d scratch dir) is unaffected, so this isolates
# exactly the reviewer's own repro: a successful stub refresh followed by
# that one mktemp failing.
real_mktemp="$(command -v mktemp)"
mktemp_fail_bin="$work/mktemp-fail-bin"
mkdir -p "$mktemp_fail_bin"
cat > "$mktemp_fail_bin/mktemp" <<WRAP
#!/usr/bin/env bash
case "\$*" in
    *.credentials.json.XXXXXX*) exit 1 ;;
    *) exec "$real_mktemp" "\$@" ;;
esac
WRAP
chmod +x "$mktemp_fail_bin/mktemp"
mktemp_fail_cred="$work/mktemp-fail-credentials.json"
write_cred "$mktemp_fail_cred" 10
before_mtime_fail="$(cat "$mktemp_fail_cred")"
before_scratch_count="$(count_refresh_scratch_dirs)"
mktemp_fail_dir="$(dirname "$mktemp_fail_cred")"
# Run under set -e in a subshell, matching how claude-sandboxed and the
# live-sync loop actually call this (a bare statement under `set -e`) -- the
# exact context the leak needed to happen in. Deliberately NOT `... || rc=$?`
# here: wrapping the substitution itself in a tested context would exempt
# everything run inside it from -e too (bash extends that exemption into
# subshells), masking exactly the failure mode this test exists to catch.
mktemp_fail_out="$(
    set -e
    PATH="$mktemp_fail_bin:$PATH" \
        STUB_MODE=success fs_claude_refresh_if_needed "$mktemp_fail_cred" "$stub" 2>&1
)"
mktemp_fail_rc=$?
if [[ "$mktemp_fail_rc" == 0 ]]; then
    ok "a failing second mktemp does not abort the caller under set -e"
else
    no "a failing second mktemp does not abort the caller under set -e" "exit $mktemp_fail_rc: $mktemp_fail_out"
fi
after_mtime_fail="$(cat "$mktemp_fail_cred")"
if [[ "$before_mtime_fail" == "$after_mtime_fail" ]]; then
    ok "a failing second mktemp leaves the real file byte-identical"
else
    no "a failing second mktemp leaves the real file byte-identical" "before: $before_mtime_fail / after: $after_mtime_fail"
fi
if [[ ! -d "$mktemp_fail_dir/.oauth_refresh.lock" ]]; then
    ok "a failing second mktemp leaves no .oauth_refresh.lock behind"
else
    no "a failing second mktemp leaves no .oauth_refresh.lock behind" "lock still exists"
    rmdir "$mktemp_fail_dir/.oauth_refresh.lock" 2>/dev/null || true
fi
mktemp_fail_legacy_lock="$(cd "$mktemp_fail_dir" && pwd -P).lock"
if [[ ! -d "$mktemp_fail_legacy_lock" ]]; then
    ok "a failing second mktemp leaves no legacy <dir>.lock behind"
else
    no "a failing second mktemp leaves no legacy <dir>.lock behind" "lock still exists"
    rmdir "$mktemp_fail_legacy_lock" 2>/dev/null || true
fi
# The stub did refresh, so the scratch dir holds the only live refresh token:
# it must be kept, and the warning must say where it is.
after_scratch_count="$(count_refresh_scratch_dirs)"
kept_scratch="$(sed -n 's/.*The new credential is in \(.*\)\/\.credentials\.json;.*/\1/p' <<<"$mktemp_fail_out" | head -1)"
if [[ "$after_scratch_count" == "$(( before_scratch_count + 1 ))" && -n "$kept_scratch" \
    && "$(jq -r '.claudeAiOauth.accessToken' "$kept_scratch/.credentials.json" 2>/dev/null)" == stub-new-access-* ]]; then
    ok "a refreshed token that cannot be merged is kept in its scratch dir, and the warning names it"
else
    no "a refreshed token that cannot be merged is kept in its scratch dir, and the warning names it" "count $before_scratch_count -> $after_scratch_count; output: $mktemp_fail_out"
fi
[[ -n "$kept_scratch" && "$kept_scratch" == /var/tmp/claude-scratch/forks/claude-fork-token-refresh.* ]] \
    && rm -rf -- "$kept_scratch"

printf '\n== a refresh is merged even when the new token does not clear the threshold ==\n'
# The stub issues an 8h token; a 10h threshold means it never clears it. The
# refresh still rotated the single-use refresh token, so discarding it would
# log the host out.
high_cred="$work/high-threshold-credentials.json"
write_cred "$high_cred" 30
FS_CLAUDE_REFRESH_BEFORE_MIN=600 STUB_MODE=success fs_claude_refresh_if_needed "$high_cred" "$stub" 2>/dev/null
high_rt="$(jq -r '.claudeAiOauth.refreshToken' "$high_cred" 2>/dev/null)"
if [[ "$high_rt" == stub-new-refresh-* ]]; then
    ok "a refresh below the threshold still lands in the real file"
else
    no "a refresh below the threshold still lands in the real file" "refreshToken is '$high_rt'"
fi

for mode in blank failexit; do
    printf '\n== a failed refresh (stub %s) leaves the real file byte-identical, and warns ==\n' "$mode"
    fail_cred="$work/fail-$mode-credentials.json"
    write_cred "$fail_cred" 10
    before="$(cat "$fail_cred")"
    fail_out="$(STUB_MODE="$mode" fs_claude_refresh_if_needed "$fail_cred" "$stub" 2>&1)"
    after="$(cat "$fail_cred")"
    if [[ "$before" == "$after" ]]; then
        ok "a failed refresh (stub $mode) leaves the file byte-identical"
    else
        no "a failed refresh (stub $mode) leaves the file byte-identical" "before: $before / after: $after"
    fi
    if [[ "$fail_out" == *"could not refresh"* ]]; then
        ok "a failed refresh (stub $mode) prints a warning"
    else
        no "a failed refresh (stub $mode) prints a warning" "$fail_out"
    fi
done

echo
echo '=== fs_claude_refresh_if_needed: a due refresh always says what became of it ==='

# The shape every line from the refresh path and the live-sync loop has: a
# local timestamp with its UTC offset, then the message.
ts_re='^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}[+-][0-9]{4} '

# expect_one_line LABEL OUTPUT PATTERN: OUTPUT is exactly one timestamped
# line, containing PATTERN, and no token.
expect_one_line() {
    local label="$1" out="$2" pat="$3" n
    n="$(grep -c . <<<"$out")"
    if [[ "$n" == 1 && "$out" =~ $ts_re && "$out" == *"$pat"* ]]; then
        ok "$label"
    else
        no "$label" "expected one timestamped line containing '$pat'; got $n: $out"
    fi
    if [[ "$out" =~ orig-(access|refresh)-token|stub-new- ]]; then
        no "$label: no token in the line" "$out"
    fi
}

printf '\n== not due: nothing at all ==\n'
quiet_cred="$work/quiet-credentials.json"
write_cred "$quiet_cred" 150
quiet_out="$(STUB_MODE=success fs_claude_refresh_if_needed "$quiet_cred" "$stub" 2>&1)"
if [[ -z "$quiet_out" ]]; then
    ok "a tick that is not due prints nothing"
else
    no "a tick that is not due prints nothing" "$quiet_out"
fi
quiet_out="$(fs_claude_refresh_if_needed "" "$stub" 2>&1)"
if [[ -z "$quiet_out" ]]; then
    ok "no credential file at all (a Keychain source) prints nothing"
else
    no "no credential file at all (a Keychain source) prints nothing" "$quiet_out"
fi

printf '\n== due: one timestamped line per outcome ==\n'
out_cred="$work/outcome-credentials.json"
write_cred "$out_cred" 30
expect_one_line "a successful refresh says so" \
    "$(STUB_MODE=success fs_claude_refresh_if_needed "$out_cred" "$stub" 2>&1)" "refreshed the host's Claude access token"

write_cred "$out_cred" 30
expect_one_line "a due refresh with no host claude says it was skipped, and why" \
    "$(fs_claude_refresh_if_needed "$out_cred" "" 2>&1)" "no host claude binary was found"

expect_one_line "a due refresh whose credential file is gone says it was skipped, and why" \
    "$(fs_claude_refresh_if_needed "$work/no-such-credentials.json" "$stub" 2>&1)" "is missing"

mkdir "$work/.oauth_refresh.lock"
expect_one_line "a due refresh blocked by a live lock says it was skipped, and why" \
    "$(FS_CLAUDE_REFRESH_LOCK_BUDGET_SEC=1 fs_claude_refresh_if_needed "$out_cred" "$stub" 2>&1)" "could not acquire"
rmdir "$work/.oauth_refresh.lock"

expect_one_line "a refresh whose claude exits non-zero names the exit status" \
    "$(STUB_MODE=failexit fs_claude_refresh_if_needed "$out_cred" "$stub" 2>&1)" "exited with status 1"

expect_one_line "a refresh whose claude leaves nothing new says so" \
    "$(STUB_MODE=noop fs_claude_refresh_if_needed "$out_cred" "$stub" 2>&1)" "left no new token behind"

: > "$work/outcome-hang-pids"
hang_start=$SECONDS
hang_out="$(STUB_MODE=hang STUB_HANG_SECS=60 STUB_HANG_PIDFILE="$work/outcome-hang-pids" \
    FS_CLAUDE_REFRESH_TIMEOUT_SEC=1 FS_CLAUDE_REFRESH_KILL_AFTER_SEC=1 \
    fs_claude_refresh_if_needed "$out_cred" "$stub" 2>&1)"
hang_secs=$(( SECONDS - hang_start ))
expect_one_line "a refresh whose claude ignores SIGTERM says it was killed" "$hang_out" "ignored SIGTERM and was killed"
if (( hang_secs < 15 )); then
    ok "a claude that ignores SIGTERM is killed, not waited on (${hang_secs}s)"
else
    no "a claude that ignores SIGTERM is killed, not waited on" "took ${hang_secs}s"
fi
while read -r p; do [[ -n "$p" ]] && kill -KILL "$p" 2>/dev/null; done < "$work/outcome-hang-pids"

race2_cred="$work/race2-credentials.json"
write_cred "$race2_cred" 20
race2_lock1="$work/.oauth_refresh.lock"
(
    mkdir "$race2_lock1"
    sleep 1.5
    tmp="$(mktemp "$work/race2-credentials.json.XXXXXX")"
    jq --argjson exp "$(( ($(date +%s) + 9000) * 1000 ))" '.claudeAiOauth.expiresAt = $exp' "$race2_cred" > "$tmp"
    mv "$tmp" "$race2_cred"
    rmdir "$race2_lock1"
) &
race2_bg=$!
race2_out="$(FS_CLAUDE_REFRESH_LOCK_BUDGET_SEC=10 fs_claude_refresh_if_needed "$race2_cred" "$stub" 2>&1)"
wait "$race2_bg"
expect_one_line "a refresh someone else did while we waited for the lock says so" "$race2_out" \
    "refreshed by another process"

printf '\n== a SIGTERM mid-refresh waits for the claude child and merges its result ==\n'
# A SIGTERM landing on the caller while it waits on `claude mcp list`
# (exactly what claude-sandboxed's cleanup trap sends the live-sync loop)
# must neither orphan the child nor lose what it wrote: once claude has
# refreshed, the scratch dir holds the only live, single-use refresh token.
# Reproduce the loop's exact setup: a subshell installing
# _fs_claude_refresh_emergency_cleanup as its own EXIT trap around the call,
# then a SIGTERM sent while the stub is still sleeping, before it succeeds.
sigterm_cred="$work/sigterm-credentials.json"
write_cred "$sigterm_cred" 10
sigterm_dir="$(dirname "$sigterm_cred")"
sigterm_lock1="$sigterm_dir/.oauth_refresh.lock"
sigterm_lock2="$(realpath -m "$sigterm_dir").lock"
before_scratch="$(count_refresh_scratch_dirs)"

(
    trap '_fs_claude_refresh_emergency_cleanup "$sigterm_lock1" "$sigterm_lock2"' EXIT
    STUB_MODE=sleep STUB_SLEEP_SECS=4 STUB_SLEEP_THEN_SUCCEED=1 \
        fs_claude_refresh_if_needed "$sigterm_cred" "$stub"
) &
sigterm_pid=$!
sleep 2
kill -TERM "$sigterm_pid" 2>/dev/null
wait "$sigterm_pid" 2>/dev/null

sigterm_at="$(jq -r '.claudeAiOauth.accessToken' "$sigterm_cred" 2>/dev/null)"
if [[ "$sigterm_at" == stub-new-access-* ]]; then
    ok "an interrupted refresh still merges the refreshed token into the real file"
else
    no "an interrupted refresh still merges the refreshed token into the real file" "accessToken is '$sigterm_at'"
fi

orphan=""
for _ in 1 2 3 4 5; do
    orphan="$(pgrep -f "$stub" 2>/dev/null || true)"
    [[ -z "$orphan" ]] && break
    sleep 1
done
if [[ -z "$orphan" ]]; then
    ok "an interrupted refresh leaves no orphaned claude process running"
else
    no "an interrupted refresh leaves no orphaned claude process running" "still running: $orphan"
    # shellcheck disable=SC2086
    kill -9 $orphan 2>/dev/null || true
fi

if [[ ! -d "$sigterm_lock1" && ! -d "$sigterm_lock2" ]]; then
    ok "an interrupted refresh still releases both lock dirs"
else
    no "an interrupted refresh still releases both lock dirs" "a lock dir is still present"
    rmdir "$sigterm_lock1" "$sigterm_lock2" 2>/dev/null || true
fi

after_scratch="$(count_refresh_scratch_dirs)"
if [[ "$after_scratch" == "$before_scratch" ]]; then
    ok "an interrupted refresh leaves no refresh scratch dir behind"
else
    no "an interrupted refresh leaves no refresh scratch dir behind" "count went from $before_scratch to $after_scratch"
fi

printf '\n== under set -e, a SIGTERM mid-refresh still merges when claude then exits non-zero ==\n'
# The live-sync loop and the k8s keeper both run under their script's
# inherited `set -e`, and errexit applies inside an EXIT trap too: the
# first failing command in it ends the trap. A claude that refreshes and
# then exits non-zero -- or one timeout had to signal, which exits 124 or
# 137 -- made the emergency cleanup's own `wait` that failing command, so
# it stopped right there: no merge of the token claude had just rotated,
# no lock release, no scratch-dir removal.
sigexit_cred="$work/sigexit-credentials.json"
write_cred "$sigexit_cred" 10
sigexit_dir="$(dirname "$sigexit_cred")"
sigexit_lock1="$sigexit_dir/.oauth_refresh.lock"
sigexit_lock2="$(realpath -m "$sigexit_dir").lock"
before_scratch="$(count_refresh_scratch_dirs)"
(
    set -e
    trap '_fs_claude_refresh_emergency_cleanup "$sigexit_lock1" "$sigexit_lock2"' EXIT
    STUB_MODE=sleep STUB_SLEEP_SECS=4 STUB_SLEEP_THEN_SUCCEED=1 STUB_SLEEP_EXIT=1 \
        fs_claude_refresh_if_needed "$sigexit_cred" "$stub"
) 2>"$work/sigexit.err" &
sigexit_pid=$!
sleep 2
kill -TERM "$sigexit_pid" 2>/dev/null
wait "$sigexit_pid" 2>/dev/null
if [[ "$(jq -r '.claudeAiOauth.accessToken' "$sigexit_cred" 2>/dev/null)" == stub-new-access-* ]]; then
    ok "an interrupted refresh whose claude exits non-zero still merges the refreshed token"
else
    no "an interrupted refresh whose claude exits non-zero still merges the refreshed token" \
        "accessToken is '$(jq -r '.claudeAiOauth.accessToken' "$sigexit_cred" 2>/dev/null)'"
fi
# A refresh merged on the way out used to be merged with stderr discarded,
# which in a run's log looks exactly like a refresh by something else.
if grep -qE "${ts_re}claude-sandboxed: refreshed the host's Claude access token" "$work/sigexit.err" \
    && grep -qE "${ts_re}claude-sandboxed: stopping with a host token refresh still running" "$work/sigexit.err"; then
    ok "a refresh merged on the way out is logged, with timestamps"
else
    no "a refresh merged on the way out is logged, with timestamps" "$(cat "$work/sigexit.err")"
fi
if [[ ! -d "$sigexit_lock1" && ! -d "$sigexit_lock2" ]]; then
    ok "an interrupted refresh whose claude exits non-zero still releases both lock dirs"
else
    no "an interrupted refresh whose claude exits non-zero still releases both lock dirs" "a lock dir is still present"
    rmdir "$sigexit_lock1" "$sigexit_lock2" 2>/dev/null || true
fi
if [[ "$(count_refresh_scratch_dirs)" == "$before_scratch" ]]; then
    ok "an interrupted refresh whose claude exits non-zero leaves no scratch dir behind"
else
    no "an interrupted refresh whose claude exits non-zero leaves no scratch dir behind" "count changed"
    for d in /var/tmp/claude-scratch/forks/claude-fork-token-refresh.*; do
        [[ -d "$d" ]] && jq -e '.claudeAiOauth.accessToken | startswith("stub-new-")' "$d/.credentials.json" >/dev/null 2>&1 \
            && rm -rf -- "$d"
    done
fi

printf '\n== a second signal during the emergency cleanup cannot cut it short ==\n'
# claude-sandboxed's cleanup, a supervisor or an impatient operator can
# signal the live-sync loop again while its EXIT trap is still waiting on the
# refresh child. Killed there, the trap never merges the token claude may
# just have rotated, and leaves the scratch dir (holding the real refresh
# token) and both lock dirs behind. Hold the cleanup in its wait on a slow
# stub, confirmed by its own "stopping with ..." line, then signal again.
for second_sig in TERM HUP; do
    resig_dir="$work/resig-$second_sig"; mkdir -p "$resig_dir"
    resig_cred="$resig_dir/credentials.json"
    write_cred "$resig_cred" 10
    resig_lock1="$resig_dir/.oauth_refresh.lock"
    resig_lock2="$(realpath -m "$resig_dir").lock"
    resig_err="$work/resig-$second_sig.err"
    before_scratch="$(count_refresh_scratch_dirs)"
    (
        set -e
        trap '_fs_claude_refresh_emergency_cleanup "$resig_lock1" "$resig_lock2"' EXIT
        STUB_MODE=sleep STUB_SLEEP_SECS=5 STUB_SLEEP_THEN_SUCCEED=1 \
            fs_claude_refresh_if_needed "$resig_cred" "$stub"
    ) 2>"$resig_err" &
    resig_pid=$!
    sleep 1.5
    kill -TERM "$resig_pid" 2>/dev/null
    for _ in $(seq 1 30); do
        grep -q "stopping with a host token refresh still running" "$resig_err" 2>/dev/null && break
        sleep 0.1
    done
    if grep -q "stopping with a host token refresh still running" "$resig_err" 2>/dev/null; then
        ok "the first TERM puts the cleanup in its wait on the refresh child (then $second_sig)"
    else
        no "the first TERM puts the cleanup in its wait on the refresh child (then $second_sig)" "$(cat "$resig_err")"
    fi
    sleep 0.5
    kill "-$second_sig" "$resig_pid" 2>/dev/null
    wait "$resig_pid" 2>/dev/null
    # On failure the stub outlives its killed parent; let it finish so what
    # it leaves behind is the state a real run would be left in.
    for _ in $(seq 1 60); do
        pgrep -f "$stub" >/dev/null 2>&1 || break
        sleep 0.1
    done
    resig_at="$(jq -r '.claudeAiOauth.accessToken' "$resig_cred" 2>/dev/null)"
    if [[ "$resig_at" == stub-new-access-* ]]; then
        ok "a $second_sig during the cleanup still lets it merge the rotated token"
    else
        no "a $second_sig during the cleanup still lets it merge the rotated token" "accessToken is '$resig_at'"
    fi
    if [[ ! -d "$resig_lock1" && ! -d "$resig_lock2" ]]; then
        ok "a $second_sig during the cleanup still lets it release both lock dirs"
    else
        no "a $second_sig during the cleanup still lets it release both lock dirs" "a lock dir is still present"
        rmdir "$resig_lock1" "$resig_lock2" 2>/dev/null || true
    fi
    if [[ "$(count_refresh_scratch_dirs)" == "$before_scratch" ]]; then
        ok "a $second_sig during the cleanup still lets it remove the scratch dir"
    else
        no "a $second_sig during the cleanup still lets it remove the scratch dir" "count changed"
        for d in /var/tmp/claude-scratch/forks/claude-fork-token-refresh.*; do
            [[ -d "$d" ]] && jq -e '.claudeAiOauth.accessToken | startswith("stub-new-")' "$d/.credentials.json" >/dev/null 2>&1 \
                && rm -rf -- "$d"
        done
    fi
done

echo
echo '=== fork-sandbox-claude-token-probe ==='

probe="$repo_dir/scripts/fork-sandbox-claude-token-probe"

printf '\n== a fully compliant claude passes every check ==\n'
probe_out="$(PROBE_BREAK_CHECK='' "$probe" --claude "$stub" 2>&1)"
probe_rc=$?
if (( probe_rc == 0 )); then
    ok "the probe exits 0 against a fully compliant stub"
else
    no "the probe exits 0 against a fully compliant stub" "rc=$probe_rc: $probe_out"
fi
if [[ "$probe_out" != *FAIL* ]]; then
    ok "the probe reports no FAIL lines against a fully compliant stub"
else
    no "the probe reports no FAIL lines against a fully compliant stub" "$probe_out"
fi

printf '\n== a probe whose claude ignores SIGTERM is killed, not waited on ==\n'
# The probe runs claude six times; with no --kill-after, one that outlives
# its SIGTERM hung the probe forever. The FS_CLAUDE_PROBE_* knobs only
# shorten the waits.
: > "$work/probe-hang-pids"
probe_hang_start=$SECONDS
probe_hang_out="$(STUB_MODE=hang STUB_HANG_SECS=60 STUB_HANG_PIDFILE="$work/probe-hang-pids" \
    FS_CLAUDE_PROBE_TIMEOUT_SEC=1 FS_CLAUDE_PROBE_KILL_AFTER_SEC=1 \
    timeout --kill-after=5 50 "$probe" --claude "$stub" 2>&1)"
probe_hang_rc=$?
probe_hang_secs=$(( SECONDS - probe_hang_start ))
if (( probe_hang_rc == 1 && probe_hang_secs < 40 )); then
    ok "a claude that ignores SIGTERM is killed, and the probe reports failure (${probe_hang_secs}s)"
else
    no "a claude that ignores SIGTERM is killed, and the probe reports failure" \
        "rc=$probe_hang_rc after ${probe_hang_secs}s: $probe_hang_out"
fi
while read -r p; do [[ -n "$p" ]] && kill -KILL "$p" 2>/dev/null; done < "$work/probe-hang-pids"

declare -A BREAK_LABELS=(
    [startup_refresh]="refresh at startup"
    [lock_live]="refresh lock path, live"
    [stale_lock]="stale lock is broken"
    [handler_401]="401 handler takes the refresh-token branch"
)
for key in startup_refresh lock_live stale_lock handler_401; do
    printf '\n== a claude that violates "%s" fails exactly that check, and exits 1 ==\n' "$key"
    broken_out="$(PROBE_BREAK_CHECK="$key" "$probe" --claude "$stub" 2>&1)"
    broken_rc=$?
    if (( broken_rc == 1 )); then
        ok "violating '$key' makes the probe exit 1"
    else
        no "violating '$key' makes the probe exit 1" "rc=$broken_rc"
    fi
    if [[ "$broken_out" == *"FAIL  ${BREAK_LABELS[$key]}"* ]]; then
        ok "violating '$key' is reported by name"
    else
        no "violating '$key' is reported by name" "$broken_out"
    fi
done

printf '\n== a claude binary without the marker strings fails the (weaker) mtime re-read check ==\n'
nomarkers_out="$("$probe" --claude "$nomarkers_stub" 2>&1)"
nomarkers_rc=$?
if (( nomarkers_rc == 1 )); then
    ok "a claude without the marker strings makes the probe exit 1"
else
    no "a claude without the marker strings makes the probe exit 1" "rc=$nomarkers_rc"
fi
if [[ "$nomarkers_out" == *"FAIL  mtime re-read"* ]]; then
    ok "the mtime re-read check is reported by name"
else
    no "the mtime re-read check is reported by name" "$nomarkers_out"
fi

echo
echo '=== fs_claude_token_contract_check (marker caching around the probe) ==='

printf '\n== the probe runs once per claude version, not once per call ==\n'
contract_dir="$work/contract-cache"
call_log="$work/probe-wrapper-calls"
: > "$call_log"
wrapper="$work/probe-wrapper.sh"
{
    printf '#!/usr/bin/env bash\n'
    printf 'printf "called\\n" >> %q\n' "$call_log"
    printf 'exec %q "$@"\n' "$probe"
} > "$wrapper"
chmod +x "$wrapper"

FS_CLAUDE_TOKEN_CONTRACT_DIR="$contract_dir" PROBE_BREAK_CHECK='' fs_claude_token_contract_check "$stub" "$wrapper" 2>/dev/null
FS_CLAUDE_TOKEN_CONTRACT_DIR="$contract_dir" PROBE_BREAK_CHECK='' fs_claude_token_contract_check "$stub" "$wrapper" 2>/dev/null
calls="$(wc -l < "$call_log" | tr -d ' ')"
if [[ "$calls" == 1 ]]; then
    ok "the probe runs exactly once across two calls for the same claude version"
else
    no "the probe runs exactly once across two calls for the same claude version" "expected 1 call, got $calls"
fi
if compgen -G "$contract_dir/*.ok" >/dev/null; then
    ok "a passing probe leaves an .ok marker"
else
    no "a passing probe leaves an .ok marker" "no .ok marker under $contract_dir"
fi

printf '\n== a held probe lock is not waited on: no probe run, a "pending" note ==\n'
contract_dir2="$work/contract-cache-2"
mkdir -p "$contract_dir2"
stub_version="$("$stub" --version)"
mkdir -p "$contract_dir2/.probe-$stub_version.lock"
: > "$call_log"
pending_out="$(FS_CLAUDE_TOKEN_CONTRACT_DIR="$contract_dir2" fs_claude_token_contract_check "$stub" "$wrapper" 2>&1)"
if [[ "$pending_out" == *pending* ]]; then
    ok "a held probe lock produces a 'pending' note instead of waiting"
else
    no "a held probe lock produces a 'pending' note instead of waiting" "$pending_out"
fi
if [[ ! -s "$call_log" ]]; then
    ok "a held probe lock means the probe itself is not run"
else
    no "a held probe lock means the probe itself is not run" "$(cat "$call_log")"
fi
if [[ ! -e "$contract_dir2/$stub_version.ok" && ! -e "$contract_dir2/$stub_version.fail" ]]; then
    ok "a held probe lock leaves no verdict marker behind"
else
    no "a held probe lock leaves no verdict marker behind" "a marker exists under $contract_dir2"
fi
rmdir "$contract_dir2/.probe-$stub_version.lock" 2>/dev/null || true

printf '\n== an unreadable claude version skips the check, and caches nothing ==\n'
noversion_stub="$work/claude-noversion"
printf '#!/usr/bin/env bash\ncat >/dev/null\nexit 0\n' > "$noversion_stub"
chmod +x "$noversion_stub"
contract_dir_nv="$work/contract-cache-noversion"
nv_out="$(printf 'the prompt\n' | FS_CLAUDE_TOKEN_CONTRACT_DIR="$contract_dir_nv" \
    fs_claude_token_contract_check "$noversion_stub" "$wrapper" 2>&1)"
if [[ -z "$(ls -A "$contract_dir_nv" 2>/dev/null)" && -z "$nv_out" ]]; then
    ok "no version means no probe, no marker and no output"
else
    no "no version means no probe, no marker and no output" "cache: $(ls -A "$contract_dir_nv" 2>/dev/null); output: $nv_out"
fi

printf '\n== a failing probe warns loudly, on the first call and every cached call after ==\n'
contract_dir3="$work/contract-cache-3"
out1="$(PROBE_BREAK_CHECK=startup_refresh FS_CLAUDE_TOKEN_CONTRACT_DIR="$contract_dir3" \
    fs_claude_token_contract_check "$stub" "$wrapper" 2>&1)"
out2="$(PROBE_BREAK_CHECK=startup_refresh FS_CLAUDE_TOKEN_CONTRACT_DIR="$contract_dir3" \
    fs_claude_token_contract_check "$stub" "$wrapper" 2>&1)"
if [[ "$out1" == *WARNING* && "$out1" == *"refresh at startup"* ]]; then
    ok "a failing probe prints a loud warning naming the failed check (fresh run)"
else
    no "a failing probe prints a loud warning naming the failed check (fresh run)" "$out1"
fi
if [[ "$out2" == *WARNING* && "$out2" == *"refresh at startup"* ]]; then
    ok "the loud warning still prints on a later, cache-hit call"
else
    no "the loud warning still prints on a later, cache-hit call" "$out2"
fi
if compgen -G "$contract_dir3/*.fail" >/dev/null; then
    ok "a failing probe leaves a .fail marker"
else
    no "a failing probe leaves a .fail marker" "no .fail marker under $contract_dir3"
fi

echo
echo '=== claude-sandboxed live-sync loop (end to end, offline) ==='

printf '\n== the sandbox credential copy follows a host refresh, and repairs a blanked copy ==\n'
sync_work="$work/sync"; mkdir -p "$sync_work/bin"
sync_bin="$sync_work/bin"

cat > "$sync_bin/sandbox-backend-test" <<'BACKEND'
#!/usr/bin/env bash
if [[ "${1-}" == --capabilities ]]; then
    printf 'toolchain=host\n'
    exit 0
fi
for ((i = 1; i <= $#; i++)); do
    if [[ "${!i}" == --bind-rw-at ]]; then
        j=$((i + 1)); k=$((i + 2))
        s="${!j}"; d="${!k}"
        if [[ "$d" == */.claude && -n "${SYNC_WATCH_DIR:-}" ]]; then
            printf '%s' "$s" > "$SYNC_WATCH_DIR/src-path"
        fi
    fi
done
sleep "${SYNC_SLEEP_SECS:-16}"
exit 0
BACKEND
chmod +x "$sync_bin/sandbox-backend-test"

cat > "$sync_bin/claude" <<'CLAUDE'
#!/usr/bin/env bash
[[ "${1:-}" == --version ]] && printf 'sync-loop-test-stub\n'
exit 0
CLAUDE
chmod +x "$sync_bin/claude"

sync_home="$sync_work/home"; mkdir -p "$sync_home"
sync_cred="$sync_work/host-credentials.json"
write_cred "$sync_cred" 240
sync_watch="$sync_work/watch"; mkdir -p "$sync_watch"
sync_wd="$sync_work/wd"; mkdir -p "$sync_wd"

(
    PATH="$sync_bin:$PATH" FORK_SANDBOX_BACKEND=test HOME="$sync_home" \
    FS_CLAUDE_TOKEN_CONTRACT_DIR="$sync_work/contract" \
    SYNC_WATCH_DIR="$sync_watch" SYNC_SLEEP_SECS=16 \
    "$repo_dir/scripts/claude-sandboxed" --claude-credentials "$sync_cred" "$sync_wd" --print hello \
        > "$sync_work/run.out" 2>&1
    echo "$?" > "$sync_work/run.rc"
) &
sync_pid=$!

# A bounded poll, not a fixed sleep -- setup time (including the one-time
# OAuth-refresh contract probe against the stub above) varies.
waited=0
while [[ ! -f "$sync_watch/src-path" && $waited -lt 40 ]]; do
    sleep 0.25
    waited=$(( waited + 1 ))
done
if [[ -f "$sync_watch/src-path" ]]; then
    ok "claude-sandboxed reaches the backend (the sync loop's own credential path is known)"
else
    no "claude-sandboxed reaches the backend (the sync loop's own credential path is known)" \
        "timed out waiting for $sync_watch/src-path; run.out: $(cat "$sync_work/run.out" 2>/dev/null)"
fi
src_path="$(cat "$sync_watch/src-path" 2>/dev/null || true)"

if [[ -n "$src_path" ]]; then
    sleep 1
    tmp="$(mktemp "$sync_work/host-credentials.json.XXXXXX")"
    jq --arg at "sync-new-access-token" --argjson exp "$(( ($(date +%s) + 25200) * 1000 ))" \
        '.claudeAiOauth.accessToken = $at | .claudeAiOauth.expiresAt = $exp' "$sync_cred" > "$tmp"
    mv "$tmp" "$sync_cred"

    followed=0
    for _ in 1 2 3 4 5 6; do
        if grep -qsF '"sync-new-access-token"' "$src_path/.credentials.json" 2>/dev/null; then
            followed=1
            break
        fi
        sleep 1
    done
    if (( followed )); then
        ok "the sandbox's credential copy follows a host refresh within a few seconds"
    else
        no "the sandbox's credential copy follows a host refresh within a few seconds" \
            "$(cat "$src_path/.credentials.json" 2>/dev/null)"
    fi

    jq '.claudeAiOauth.accessToken = "" | .claudeAiOauth.refreshToken = ""' "$src_path/.credentials.json" \
        > "$src_path/.credentials.json.tmp" 2>/dev/null \
        && mv "$src_path/.credentials.json.tmp" "$src_path/.credentials.json"

    repaired=0
    for _ in 1 2 3 4 5 6; do
        if grep -qsF '"sync-new-access-token"' "$src_path/.credentials.json" 2>/dev/null; then
            repaired=1
            break
        fi
        sleep 1
    done
    if (( repaired )); then
        ok "a blanked sandbox credential copy is repaired from the host's copy"
    else
        no "a blanked sandbox credential copy is repaired from the host's copy" \
            "$(cat "$src_path/.credentials.json" 2>/dev/null)"
    fi
fi

wait "$sync_pid"
run_rc="$(cat "$sync_work/run.rc" 2>/dev/null || echo unknown)"
if [[ "$run_rc" == 0 ]]; then
    ok "the claude-sandboxed run under test exits 0"
else
    no "the claude-sandboxed run under test exits 0" "rc=$run_rc: $(cat "$sync_work/run.out" 2>/dev/null)"
fi
if [[ -n "$src_path" && ! -d "$(dirname "$src_path")" ]]; then
    ok "the per-run state dir, and with it the sync loop, is gone once claude-sandboxed exits"
else
    no "the per-run state dir, and with it the sync loop, is gone once claude-sandboxed exits" \
        "$(dirname "${src_path:-unknown}") still exists"
fi

printf '\n== a foreign lock held by someone else survives the loop'"'"'s own exit ==\n'
# Regression test: the live-sync loop's EXIT trap
# (_fs_claude_refresh_emergency_cleanup) used to rmdir both shared claude
# lock dirs unconditionally on every exit, even when this run never took
# them -- breaking claude's refresh mutual exclusion for the whole host the
# instant any step ended. Reproduce exactly that: pre-create both lock dirs
# as if another process (the host's interactive claude, or another step's
# own loop) holds them, then run claude-sandboxed against a credential far
# from expiry (so fs_claude_refresh_if_needed's own tick never takes them
# either) and let it exit normally. Both foreign locks must still be there
# afterwards.
foreign_work="$work/foreign-lock"; mkdir -p "$foreign_work/bin"
foreign_bin="$foreign_work/bin"
cp "$sync_bin/sandbox-backend-test" "$foreign_bin/sandbox-backend-test"
cp "$sync_bin/claude" "$foreign_bin/claude"

foreign_home="$foreign_work/home"; mkdir -p "$foreign_home"
foreign_cred="$foreign_work/host-credentials.json"
write_cred "$foreign_cred" 240
foreign_wd="$foreign_work/wd"; mkdir -p "$foreign_wd"

foreign_dir="$foreign_work"
foreign_lock1="$foreign_dir/.oauth_refresh.lock"
foreign_lock2="$("$FS_REALPATH" -m "$foreign_dir").lock"
mkdir "$foreign_lock1" "$foreign_lock2"

PATH="$foreign_bin:$PATH" FORK_SANDBOX_BACKEND=test HOME="$foreign_home" \
    FS_CLAUDE_TOKEN_CONTRACT_DIR="$foreign_work/contract" \
    SYNC_SLEEP_SECS=3 \
    "$repo_dir/scripts/claude-sandboxed" --claude-credentials "$foreign_cred" "$foreign_wd" --print hello \
        > "$foreign_work/run.out" 2>&1
foreign_rc=$?

if [[ "$foreign_rc" == 0 ]]; then
    ok "the run under test (with pre-existing foreign locks) exits 0"
else
    no "the run under test (with pre-existing foreign locks) exits 0" \
        "rc=$foreign_rc: $(cat "$foreign_work/run.out" 2>/dev/null)"
fi
if [[ -d "$foreign_lock1" ]]; then
    ok "a foreign .oauth_refresh.lock this run never took survives its exit"
else
    no "a foreign .oauth_refresh.lock this run never took survives its exit" \
        "$foreign_lock1 was removed"
fi
if [[ -d "$foreign_lock2" ]]; then
    ok "a foreign legacy <dir>.lock this run never took survives its exit"
else
    no "a foreign legacy <dir>.lock this run never took survives its exit" \
        "$foreign_lock2 was removed"
fi
rmdir "$foreign_lock1" "$foreign_lock2" 2>/dev/null || true

printf '\n== a due refresh whose claude outlives SIGTERM: the loop reports it and keeps syncing ==\n'
# The incident this reproduces: the host token dropped below the 120-minute
# threshold while the live-sync loop was running, the sandbox's own claude
# blanked its copy, and from then on nothing -- no refresh line, no lock
# line, no failure warning, and no further sync either, until the sandbox's
# token expired and the run died with it.
#
# Every path through a due fs_claude_refresh_if_needed call prints a line,
# so a loop that is still ticking cannot be that quiet: it has to have been
# stuck. The one place it can stick for good is its `wait` on the refresh's
# `timeout 40 claude mcp list` child -- timeout sends SIGTERM at 40s and,
# with no --kill-after, then waits for as long as claude takes to act on it.
# A claude that outlives SIGTERM therefore wedges the loop silently and
# indefinitely, and the sandbox copy is never repaired again.
#
# Staged exactly that way: a token with hours left at launch (so the
# pre-step does not refresh), pushed below the threshold mid-run, a stub
# claude that ignores SIGTERM, and the sandbox copy blanked once the
# refresh is under way. The loop must say what became of the refresh within
# 50s of it starting (comfortably past the old 40s SIGTERM, so a claude
# that merely took its time is not what fails this) and must repair the
# blanked copy. The FS_CLAUDE_* knobs below only shorten the waits.
wedge_work="$work/wedge"
mkdir -p "$wedge_work/bin" "$wedge_work/home" "$wedge_work/wd" "$wedge_work/watch" "$wedge_work/contract"
cat > "$wedge_work/bin/sandbox-backend-test" <<'BACKEND'
#!/usr/bin/env bash
if [[ "${1-}" == --capabilities ]]; then
    printf 'toolchain=host\n'
    exit 0
fi
for ((i = 1; i <= $#; i++)); do
    if [[ "${!i}" == --bind-rw-at ]]; then
        j=$((i + 1)); k=$((i + 2))
        if [[ "${!k}" == */.claude ]]; then
            printf '%s' "${!j}" > "$SYNC_WATCH_DIR/src-path"
        fi
    fi
done
while [[ ! -e "$SYNC_RELEASE" ]] && (( SECONDS < 240 )); do
    sleep 0.2
done
exit 0
BACKEND
chmod +x "$wedge_work/bin/sandbox-backend-test"
cp "$stub" "$wedge_work/bin/claude"
# The stub's version already has a passing contract verdict, so the
# pre-step never runs the probe against a claude that hangs.
: > "$wedge_work/contract/$("$stub" --version).ok"
wedge_cred="$wedge_work/host-credentials.json"
write_cred "$wedge_cred" 240
wedge_pids="$wedge_work/hang-pids"
: > "$wedge_pids"
: > "$wedge_work/calls"

PATH="$wedge_work/bin:$PATH" FORK_SANDBOX_BACKEND=test HOME="$wedge_work/home" \
    FS_CLAUDE_TOKEN_CONTRACT_DIR="$wedge_work/contract" \
    SYNC_WATCH_DIR="$wedge_work/watch" SYNC_RELEASE="$wedge_work/release" \
    STUB_MODE=hang STUB_HANG_SECS=180 STUB_HANG_PIDFILE="$wedge_pids" \
    STUB_CALL_LOG="$wedge_work/calls" \
    FS_CLAUDE_SYNC_REFRESH_TICKS=2 FS_CLAUDE_REFRESH_TIMEOUT_SEC=2 FS_CLAUDE_REFRESH_KILL_AFTER_SEC=2 \
    "$repo_dir/scripts/claude-sandboxed" --claude-credentials "$wedge_cred" "$wedge_work/wd" --print hello \
        > "$wedge_work/run.out" 2>&1 &
wedge_run=$!

waited=0
while [[ ! -f "$wedge_work/watch/src-path" && $waited -lt 80 ]]; do
    sleep 0.25
    waited=$(( waited + 1 ))
done
wedge_src="$(cat "$wedge_work/watch/src-path" 2>/dev/null || true)"

if [[ -z "$wedge_src" ]]; then
    no "claude-sandboxed reaches the backend for the wedge reproduction" "$(cat "$wedge_work/run.out" 2>/dev/null)"
else
    # Below the threshold, same tokens: only the clock moved.
    tmp="$(mktemp "$wedge_work/host-credentials.json.XXXXXX")"
    jq --argjson exp "$(( ($(date +%s) + 119 * 60) * 1000 ))" '.claudeAiOauth.expiresAt = $exp' \
        "$wedge_cred" > "$tmp"
    mv "$tmp" "$wedge_cred"

    # The old loop only refreshes every 30th tick, so allow for that.
    waited=0
    while ! grep -qs '^mcp list' "$wedge_work/calls" && (( waited < 90 )); do
        sleep 1
        waited=$(( waited + 1 ))
    done
    if grep -qs '^mcp list' "$wedge_work/calls"; then
        ok "the live-sync loop starts a host refresh once the token is due"
    else
        no "the live-sync loop starts a host refresh once the token is due" "$(cat "$wedge_work/run.out")"
    fi

    jq '.claudeAiOauth.accessToken = "" | .claudeAiOauth.refreshToken = "" | .claudeAiOauth.expiresAt = 0' \
        "$wedge_src/.credentials.json" > "$wedge_src/.credentials.json.tmp" 2>/dev/null \
        && mv "$wedge_src/.credentials.json.tmp" "$wedge_src/.credentials.json"

    reported=0
    repaired=0
    for _ in $(seq 1 50); do
        grep -qs 'could not refresh' "$wedge_work/run.out" && reported=1
        grep -qsF '"orig-access-token"' "$wedge_src/.credentials.json" && repaired=1
        (( reported && repaired )) && break
        sleep 1
    done
    if (( reported )); then
        ok "a due refresh whose claude outlives SIGTERM still reports its outcome"
    else
        no "a due refresh whose claude outlives SIGTERM still reports its outcome" \
            "nothing within 50s; run output: $(cat "$wedge_work/run.out")"
    fi
    if (( repaired )); then
        ok "the loop survives it: a blanked sandbox copy is still repaired"
    else
        no "the loop survives it: a blanked sandbox copy is still repaired" \
            "$(cat "$wedge_src/.credentials.json" 2>/dev/null)"
    fi
fi

# Never leave a hung stub behind, whatever the outcome above.
: > "$wedge_work/release"
while read -r p; do
    [[ -n "$p" ]] && kill -KILL "$p" 2>/dev/null
done < "$wedge_pids"
wait "$wedge_run" 2>/dev/null
while read -r p; do
    [[ -n "$p" ]] && kill -KILL "$p" 2>/dev/null
done < "$wedge_pids"

if grep -qE 'orig-(access|refresh)-token|stub-new-' "$wedge_work/run.out"; then
    no "no token appears in the run's output" "$(grep -E 'orig-|stub-new-' "$wedge_work/run.out")"
else
    ok "no token appears in the run's output"
fi
if [[ ! -d "$wedge_work/.oauth_refresh.lock" && ! -d "$(realpath -m "$wedge_work").lock" ]]; then
    ok "both host lock dirs are released once the run is over"
else
    no "both host lock dirs are released once the run is over" "a lock dir is still present"
fi
loop_lines="$(grep -E 'sandbox copy|could not refresh|host token refresh|refreshed the host' "$wedge_work/run.out" || true)"
untimed="$(grep -vE "$ts_re" <<<"$loop_lines" | grep . || true)"
if [[ -n "$loop_lines" && -z "$untimed" ]]; then
    ok "every line the live-sync loop and its refresh print is timestamped"
else
    no "every line the live-sync loop and its refresh print is timestamped" "${untimed:-no loop lines at all}"
fi

printf '\n== the live-sync loop never stops unseen ==\n'
# start_loop_run TAG: a claude-sandboxed run whose backend holds until
# $death_work/TAG.release exists, with a token far from due. Sets run_pid
# and loop_pid (the forked subshell that is the loop: the run's only child
# besides the backend, and the one still running claude-sandboxed itself).
death_work="$work/death"
mkdir -p "$death_work/bin" "$death_work/home" "$death_work/wd" "$death_work/contract"
cp "$wedge_work/bin/sandbox-backend-test" "$death_work/bin/sandbox-backend-test"
cp "$stub" "$death_work/bin/claude"
: > "$death_work/contract/$("$stub" --version).ok"
start_loop_run() {
    local tag="$1" i
    mkdir -p "$death_work/$tag-watch"
    write_cred "$death_work/$tag-credentials.json" 240
    PATH="$death_work/bin:$PATH" FORK_SANDBOX_BACKEND=test HOME="$death_work/home" \
        FS_CLAUDE_TOKEN_CONTRACT_DIR="$death_work/contract" \
        SYNC_WATCH_DIR="$death_work/$tag-watch" SYNC_RELEASE="$death_work/$tag.release" \
        "$repo_dir/scripts/claude-sandboxed" --claude-credentials "$death_work/$tag-credentials.json" \
            "$death_work/wd" --print hello > "$death_work/$tag.out" 2>&1 &
    run_pid=$!
    loop_pid=""
    for (( i = 0; i < 80; i++ )); do
        if [[ -f "$death_work/$tag-watch/src-path" ]]; then
            loop_pid="$(ps -o pid=,args= --ppid "$run_pid" 2>/dev/null \
                | awk '/claude-sandboxed/ { print $1; exit }')"
            [[ -n "$loop_pid" ]] && break
        fi
        sleep 0.25
    done
}

start_loop_run term
if [[ -n "$loop_pid" ]]; then
    kill -TERM "$loop_pid"
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        grep -qs 'live-sync loop stopped' "$death_work/term.out" && break
        sleep 0.5
    done
    term_line="$(grep 'live-sync loop stopped' "$death_work/term.out" || true)"
    if [[ "$term_line" =~ $ts_re && "$term_line" == *"exit status 143"* && "$term_line" == *"still going"* ]]; then
        ok "a loop killed by a stray SIGTERM says so, with its exit status, while the run goes on"
    else
        no "a loop killed by a stray SIGTERM says so, with its exit status, while the run goes on" \
            "$(cat "$death_work/term.out")"
    fi
else
    no "a loop killed by a stray SIGTERM says so, with its exit status, while the run goes on" \
        "could not find the loop's pid; $(cat "$death_work/term.out")"
fi
: > "$death_work/term.release"
wait "$run_pid" 2>/dev/null

start_loop_run kill
if [[ -n "$loop_pid" ]]; then
    kill -KILL "$loop_pid"
    sleep 1
    : > "$death_work/kill.release"
    wait "$run_pid" 2>/dev/null
    kill_line="$(grep 'live-sync loop had already stopped' "$death_work/kill.out" || true)"
    if [[ "$kill_line" =~ $ts_re && "$kill_line" == *"exit status 137"* ]]; then
        ok "a loop SIGKILLed mid-run, which cannot report itself, is reported when the run ends"
    else
        no "a loop SIGKILLed mid-run, which cannot report itself, is reported when the run ends" \
            "$(cat "$death_work/kill.out")"
    fi
else
    : > "$death_work/kill.release"
    wait "$run_pid" 2>/dev/null
    no "a loop SIGKILLed mid-run, which cannot report itself, is reported when the run ends" \
        "could not find the loop's pid; $(cat "$death_work/kill.out")"
fi

if ! grep -qs 'live-sync loop' "$sync_work/run.out" "$foreign_work/run.out" "$wedge_work/run.out"; then
    ok "a run whose loop is stopped the normal way says nothing about it"
else
    no "a run whose loop is stopped the normal way says nothing about it" \
        "$(grep -h 'live-sync loop' "$sync_work/run.out" "$foreign_work/run.out" "$wedge_work/run.out")"
fi

printf '\n%d passed, %d failed\n' "$pass" "$fail"
(( fail == 0 ))
