#!/usr/bin/env bash
# fork-sandbox-k8s-cred-follow-test.sh -- a cluster seat's Claude credential
# keeper follows a credential mounted the way a Kubernetes Secret is.
#
# A mounted Secret is a directory of symlinks: credentials.json ->
# ..data/credentials.json, and ..data -> ..<timestamp>/. When the Secret
# changes, the kubelet writes a new ..<timestamp>/, swaps ..data, and
# deletes the old directory. A run handed the fully resolved path names
# that old directory, so its keeper never sees a newer token again. This
# suite drives the same entry point a postmaster seat uses
# (`fork-sandbox.sh --k8s`, with CLAUDE_CREDENTIALS in claude.env) against
# a stubbed kubectl and git, swaps the Secret mid-run, and checks that
# run.env records the unresolved path and the keeper pushes the new token.
# A plain (non-symlink) credential file is recorded exactly as before:
# fully resolved, directory symlinks included.
#
# Fixture names are invented; the cluster is a stub, nothing is contacted.
#
# Usage: tests/fork-sandbox-k8s-cred-follow-test.sh

set -uo pipefail

export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
unset CLAUDECODE CLAUDE_CODE_SESSION_ID CLAUDE_CONFIG_DIR KUBERNETES_SERVICE_HOST \
    FORK_SANDBOX_CLAUDE_CREDENTIALS_VIA FORK_SANDBOX_CLAUDE_CREDENTIALS_RESOLVED

repo_dir="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
fs_sh="$repo_dir/scripts/fork-sandbox.sh"

pass=0
fail=0
tmpdirs=()
bg_pid=""
cleanup() {
    [[ -z "$bg_pid" ]] || { kill "$bg_pid" 2>/dev/null; wait "$bg_pid" 2>/dev/null; }
    local d
    for d in "${tmpdirs[@]-}"; do
        [[ -n "$d" && -d "$d" ]] && rm -rf -- "$d"
    done
}
trap cleanup EXIT

ok() { printf '  ok    %s\n' "$1"; pass=$(( pass + 1 )); }
no() { printf '  FAIL  %s\n' "$1"; [[ -n "${2:-}" ]] && printf '        %s\n' "$2"; fail=$(( fail + 1 )); }
equals() {
    local label="$1" want="$2" got="$3"
    if [[ "$want" == "$got" ]]; then ok "$label"; else no "$label" "want '$want', got '$got'"; fi
}

# wait_for <seconds> <command...>: polls the command every 0.5s until it
# succeeds or the time runs out.
wait_for() {
    local deadline=$(( SECONDS + $1 )); shift
    until "$@"; do
        (( SECONDS < deadline )) || return 1
        sleep 0.5
    done
}

work="$(realpath "$(mktemp -d)")"; tmpdirs+=("$work")
mkdir -p "$work/stub" "$work/cfg" "$work/home/src"

# kubectl: enough of a cluster for submit, wait and collect. The proxy
# push (`exec ... -claude-proxy -- sh -c`) appends the nginx line it was
# fed on stdin to $K8S_STUB_PUSHES, one per push; the run's sentinel read
# succeeds only once $K8S_STUB_SENTINEL exists, so the wait (and with it
# the keeper) lasts until the test writes it.
cat > "$work/stub/kubectl" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$K8S_STUB_LOG"
case " $* " in
    *"-claude-proxy -- sh -c "*)
        { cat; printf '\n'; } >> "$K8S_STUB_PUSHES"; exit 0 ;;
    *" apply -f -"*) cat >/dev/null; exit 0 ;;
    *" get pod -l job-name="*) printf 'stub-pod\n' ;;
    *" -o jsonpath={.status.phase} "*) printf 'Running\n' ;;
    *" get job "*" -o jsonpath={.metadata.uid}"*) printf 'stub-job-uid' ;;
    *" get pod "*) printf '{"spec":{"containers":[{"name":"agent"}]}}\n' ;;
    *" get "*) printf 'stub-pod\n' ;;
    *" cat /work/.run-complete "*)
        [[ -f "$K8S_STUB_SENTINEL" ]] || exit 1
        cat "$K8S_STUB_SENTINEL" ;;
    *" tar cf - -C /work/outbox "*) exit 1 ;;
esac
exit 0
STUB
# git: the ext:: push is a no-op, and the fetch lands the branch at HEAD.
cat > "$work/stub/git" <<'STUB'
#!/usr/bin/env bash
case " $* " in
    *" push "*) exit 0 ;;
    *" fetch "*)
        for arg in "$@"; do
            case "$arg" in
                refs/heads/*:refs/heads/*)
                    /usr/bin/git update-ref "refs/heads/${arg#*:}" "$(/usr/bin/git rev-parse HEAD)" ;;
            esac
        done
        exit 0 ;;
esac
exec /usr/bin/git "$@"
STUB
chmod +x "$work/stub/kubectl" "$work/stub/git"

cat > "$work/cfg/k8s.env" <<'CONF'
K8S_CONTEXT=test-context
K8S_NAMESPACE=fork-sandbox-test
K8S_IMAGE=registry.example/you/fork-sandbox:latest
K8S_PROXY_UPSTREAM=https://openrouter.ai
K8S_DENIED_PROBE=10.0.0.1:443
K8S_RUN_TTL=1800
CONF

proj="$work/home/src/widget"
mkdir -p "$proj"
git -C "$proj" init -q
git -C "$proj" -c user.email=t@fork-sandbox.invalid -c user.name=Tester \
    commit -q --allow-empty -m init
mkdir -p /var/tmp/claude-scratch
handoff_dir="$(mktemp -d /var/tmp/claude-scratch/fs-k8s-cred-follow-test.XXXXXX)"
tmpdirs+=("$handoff_dir")
printf 'Do the thing.\n' > "$handoff_dir/handoff.md"

# Far from expiry, so neither submit nor the keeper tries a refresh.
future_ms=$(( ($(date +%s) + 21600) * 1000 ))
write_cred() {
    jq -n --arg at "$2" --argjson exp "$future_ms" \
        '{claudeAiOauth: {accessToken: $at, refreshToken: "rt", expiresAt: $exp, scopes: ["user:inference"]}}' \
        > "$1"
}

# launch <tag> <credential path>: one `fork-sandbox.sh --k8s` claude run,
# in the background, with CLAUDE_CREDENTIALS naming the credential the way
# a postmaster's claude.env does. Sets bg_pid, run_out, run_pushes,
# run_sentinel.
launch() {
    local tag="$1" cred="$2"
    printf 'CLAUDE_CREDENTIALS=%s\n' "$cred" > "$work/cfg/claude.env"
    run_out="$work/$tag.out" run_pushes="$work/$tag.pushes" run_sentinel="$work/$tag.sentinel"
    HOME="$work/home" PATH="$work/stub:$PATH" FORK_SANDBOX_CONFIG_DIR="$work/cfg" \
        K8S_STUB_LOG="$work/$tag.kubectl.log" K8S_STUB_PUSHES="$run_pushes" \
        K8S_STUB_SENTINEL="$run_sentinel" \
        "$fs_sh" --k8s --harness claude --model sonnet --branch "fs-cred-follow-$tag" \
        "$proj" "$handoff_dir/handoff.md" > "$run_out" 2>&1 &
    bg_pid=$!
}

# finish: lets the stubbed pod complete and waits for the run to exit.
# Sets run_rc and run_dir.
finish() {
    printf '0\n' > "$run_sentinel"
    run_rc=0
    wait "$bg_pid" || run_rc=$?
    bg_pid=""
    run_dir="$(sed -n 's/^  run dir:  *//p' "$run_out" | head -1)"
    [[ -n "$run_dir" && -d "$run_dir" ]] && tmpdirs+=("$run_dir")
}

pushed() { grep -qF "\"$1\"" "$run_pushes" 2>/dev/null; }

printf '== a Secret-mounted credential is followed across a swap ==\n'
sec="$work/secret"
mkdir -p "$sec/..ts1"
write_cred "$sec/..ts1/credentials.json" secret-tok-1
ln -s ..ts1 "$sec/..data"
ln -s ..data/credentials.json "$sec/credentials.json"

launch secret "$sec/credentials.json"
if wait_for 60 pushed secret-tok-1; then
    ok "the keeper pushes the Secret's first token"
else
    no "the keeper pushes the Secret's first token" "$(tail -20 "$run_out")"
fi
# The kubelet's update: a new versioned directory, ..data swapped by a
# rename over it, the old directory deleted.
mkdir "$sec/..ts2"
write_cred "$sec/..ts2/credentials.json" secret-tok-2
ln -s ..ts2 "$sec/..data_tmp"
mv -T "$sec/..data_tmp" "$sec/..data"
rm -rf -- "$sec/..ts1"
if wait_for 10 pushed secret-tok-2; then
    ok "after the swap, the keeper pushes the new token"
else
    no "after the swap, the keeper pushes the new token" \
        "pushes: $(cat "$run_pushes" 2>/dev/null) out: $(tail -20 "$run_out")"
fi
finish
equals "the run completes" 0 "$run_rc"
equals "run.env records the credential path unresolved" \
    "CLAUDE_CREDENTIAL_PATH=$sec/credentials.json" \
    "$(grep '^CLAUDE_CREDENTIAL_PATH=' "$run_dir/run.env" 2>/dev/null)"
equals "run.env's credential source is the unresolved path too" \
    "claude_credentials_source=$sec/credentials.json" \
    "$(grep '^claude_credentials_source=' "$run_dir/run.env" 2>/dev/null)"
# A usage-limit cooldown found at collect is keyed on the file the source
# named at submit, not on whatever the link names by the time collect runs.
equals "run.env keys a cooldown on the file the source named at submit" \
    "claude_credentials_cooldown_key=$(realpath -m "$sec/..ts1/credentials.json")" \
    "$(grep '^claude_credentials_cooldown_key=' "$run_dir/run.env" 2>/dev/null)"

printf '\n== a plain credential file is recorded as before ==\n'
# A directory symlink on the way to a plain file is still resolved, as
# `realpath -m` always did: only a symlink in the final component is kept.
mkdir -p "$work/plain-real"
write_cred "$work/plain-real/credentials.json" plain-tok-1
ln -s plain-real "$work/plain-link"
launch plain "$work/plain-link/credentials.json"
if wait_for 60 pushed plain-tok-1; then
    ok "the keeper pushes a plain file's token"
else
    no "the keeper pushes a plain file's token" "$(tail -20 "$run_out")"
fi
write_cred "$work/plain-real/credentials.json.new" plain-tok-2
mv -f "$work/plain-real/credentials.json.new" "$work/plain-real/credentials.json"
if wait_for 10 pushed plain-tok-2; then
    ok "a rewritten plain file's new token is pushed"
else
    no "a rewritten plain file's new token is pushed" "pushes: $(cat "$run_pushes" 2>/dev/null)"
fi
finish
equals "the plain run completes" 0 "$run_rc"
equals "run.env records a plain file's path fully resolved, as before" \
    "CLAUDE_CREDENTIAL_PATH=$(realpath -m "$work/plain-link/credentials.json")" \
    "$(grep '^CLAUDE_CREDENTIAL_PATH=' "$run_dir/run.env" 2>/dev/null)"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
(( fail == 0 ))
