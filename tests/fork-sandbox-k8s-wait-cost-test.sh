#!/usr/bin/env bash
# fork-sandbox-k8s-wait-cost-test.sh — what a waiting k8s seat costs per
# poll, and that the claude credential keeper still notices every rotation.
#
# Usage: tests/fork-sandbox-k8s-wait-cost-test.sh
#
# A postmaster runs one `fork-sandbox-k8s.sh run` client per cluster seat,
# and each spends nearly all its life blocked in cmd_wait: the poll loop
# (one sentinel read and the pod/job liveness reads every 10s, plus the
# runner check on a composed seat) beside the claude credential keeper (a
# 2s loop). This drives that waiting phase -- `wait --run-dir`, the same
# call run and resume make through k8s_run_tail -- against a stubbed
# kubectl, for a plain pi seat (no credential, so no keeper), a plain
# claude seat and a composed one (RUNNER=1, a claude credential), and
# counts per 10s poll:
#   - kubectl invocations, from the stub's argv log;
#   - processes started, all kinds: the command runs as pid 1's child in a
#     fresh pid namespace (`unshare -rpf --mount-proc`), where the last pid
#     /proc/loadavg reports is how many processes it has started (the
#     method tests/postmaster/27-pass-cost.sh uses). Skipped, and said so,
#     where unprivileged pid namespaces are unavailable.
# Each figure is the difference between a run of COST_LONG and one of
# COST_SHORT polls, divided by the difference, so the fixed startup and
# completion cost cancels out. COST_LONG - COST_SHORT is 6 polls, one
# minute, which holds exactly one of the keeper's every-30-ticks refresh
# checks, as a minute of real waiting does.
#
# The keeper's ticks are made deterministic, not timed: a stubbed `sleep`
# recognizes the keeper's `sleep 2` (its stdout is /dev/null -- the keeper
# drops it first thing) and blocks it on a FIFO, and the poll loop's
# `sleep 10` releases exactly five keeper ticks, one at a time, before it
# returns. The final sentinel read waits for the keeper to finish the tick
# it is in, so every poll costs the same five keeper ticks.
#
# The credential checks step the keeper by hand, one tick at a time, and
# require a rotated token to be pushed on the very next tick, for a
# rewrite in place at the same size, a rewrite at a different size, and a
# symlink swap to a new target the way a mounted Secret updates (with the
# new target's size and mtime equal to the old one's).
#
# The managed codex keeper (30s ticks) is stepped the same way: an idle
# tick does not re-read the auth file, a rotated file is pushed on the
# next tick, and its near-expiry warning still comes from the clock alone,
# with the file untouched.
#
# Per-poll figures for the record (processes include the stubbed kubectl
# and sleep themselves, one process per invocation, as the real ones are):
#   before:                  pi 8 / 3 kubectl, claude 43.7 / 3,
#                            composed 46.7 / 4
#   keeper reads on change:  claude 18.7 / 3, composed 21.7 / 4
#   poll loop spawns less:   pi 4 / 3, claude 14.7 / 3, composed 16.7 / 4
#   quota-blocked submit, per 10s quota poll: 7.5 before, 5.2 after, with
#   the same kubectl calls
# The ceilings below fail a regression to anything near those figures.

set -uo pipefail

export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
# No host claude binary: the keeper's refresh check must stay a no-op.
export PATH=/usr/local/bin:/usr/bin:/bin:/usr/local/sbin:/usr/sbin:/sbin

repo_dir="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
# COST_K8S_SH: measure another copy of the script (an older revision, for
# the before figures below), from the same scripts/ directory.
k8s_sh="${COST_K8S_SH:-$repo_dir/scripts/fork-sandbox-k8s.sh}"

# Per-poll ceilings. Measured after the change: see the header.
COST_PI_MAX_PROCS=${COST_PI_MAX_PROCS:-5}
COST_PLAIN_MAX_PROCS=${COST_PLAIN_MAX_PROCS:-16}
COST_COMPOSED_MAX_PROCS=${COST_COMPOSED_MAX_PROCS:-18}
COST_QUOTA_MAX_PROCS=${COST_QUOTA_MAX_PROCS:-6}
COST_PLAIN_KUBECTL=3
COST_COMPOSED_KUBECTL=4
COST_SHORT=2
COST_LONG=8

pass=0; fail=0
cost_tmp="$(mktemp -d)"
cleanup() { [[ -n "${COST_KEEP_TMP:-}" ]] || rm -rf -- "$cost_tmp"; }
trap cleanup EXIT
ok() { printf '  ok    %s\n' "$1"; pass=$(( pass + 1 )); }
no() { printf '  FAIL  %s\n' "$1"; [[ -n "${2:-}" ]] && printf '        %s\n' "$2"; fail=$(( fail + 1 )); }

config_dir="$cost_tmp/config"; mkdir -p "$config_dir"
cat > "$config_dir/k8s.env" <<'CONF'
K8S_CONTEXT=test-context
K8S_NAMESPACE=fork-sandbox-test
K8S_IMAGE=registry.example/you/fork-sandbox:latest
K8S_PROXY_UPSTREAM=https://openrouter.ai
K8S_DENIED_PROBE=10.0.0.1:443
K8S_RUN_TTL=1800
CONF
install -m 600 /dev/null "$config_dir/pi.env"
printf 'OPENROUTER_API_KEY=sk-test-dummy\n' >> "$config_dir/pi.env"

stub_dir="$cost_tmp/stubs"; mkdir -p "$stub_dir"
# The stubs spawn nothing themselves (builtins only), so each invocation is
# exactly one process, the same as the real binary it stands in for.
cat > "$stub_dir/kubectl" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$COST_LOG"
case " $* " in
    *" get pod -l job-name="*) printf 'stub-pod\n' ;;
    *" get pod "*" -o json "*) printf '%s' "$COST_POD_JSON" ;;
    *" get pod "*) printf 'Running' ;;
    *" get job "*) printf 'False' ;;
    *" cat /work/.run-complete "*)
        if [[ -n "${COST_DONE:-}" ]]; then
            [[ -f "$COST_DONE" ]] || exit 1
            printf '0\n'; exit 0
        fi
        n=0
        [[ -f "$COST_COUNTER" ]] && read -r n < "$COST_COUNTER"
        n=$(( n + 1 ))
        printf '%s\n' "$n" > "$COST_COUNTER"
        (( n > COST_TICKS )) || exit 1
        # Let the keeper finish the tick it is in before the wait ends.
        [[ "$COST_KEEPER" == 1 ]] || { printf '0\n'; exit 0; }
        exec 3<>"$COST_READY_FIFO"
        read -r -t 30 -u 3 _ || true
        printf '0\n' ;;
    *"-claude-proxy -- sh -c "*|*"-codex-proxy -- sh -c "*)
        if [[ -n "${COST_CAPTURE:-}" ]]; then
            : > "$COST_CAPTURE"
            while IFS= read -r line; do printf '%s\n' "$line" >> "$COST_CAPTURE"; done
        else
            while IFS= read -r _; do :; done
        fi ;;
    *" apply -f -"*) while IFS= read -r _; do :; done ;;
esac
exit 0
STUB
cat > "$stub_dir/sleep" <<'STUB'
#!/usr/bin/env bash
[[ -n "${COST_READY_FIFO:-}" ]] || exit 0
exec 3<>"$COST_READY_FIFO" 4<>"$COST_GO_FIFO"
case "$1" in
    2|30)
        # Only a keeper's tick (claude: 2s, codex: 30s) sleeps with stdout
        # on /dev/null.
        [[ /proc/self/fd/1 -ef /dev/null ]] || exit 0
        printf 'r\n' >&3
        read -r -t 30 -u 4 _ || true ;;
    10)
        [[ "$COST_KEEPER" == 1 ]] || exit 0
        if [[ -n "${COST_DONE:-}" ]]; then
            # Stepped by hand: the poll loop just idles.
            exec 5<>"$COST_IDLE_FIFO"
            read -r -t 0.2 -u 5 _ || true
            exit 0
        fi
        for _ in 1 2 3 4 5; do
            read -r -t 30 -u 3 _ || exit 0
            printf 'g\n' >&4
        done ;;
esac
exit 0
STUB
chmod +x "$stub_dir/kubectl" "$stub_dir/sleep"
# The rotation checks also count the keeper's reads of the credential (its
# jq calls), to show an idle tick really skips the read.
jq_stub_dir="$cost_tmp/jq-stub"; mkdir -p "$jq_stub_dir"
cat > "$jq_stub_dir/jq" <<STUB
#!/usr/bin/env bash
[[ -z "\${COST_JQ_LOG:-}" ]] || printf 'jq\n' >> "\$COST_JQ_LOG"
# A transient read failure, while the file COST_JQ_FAIL names exists.
[[ -z "\${COST_JQ_FAIL:-}" || ! -e "\$COST_JQ_FAIL" ]] || exit 5
exec $(type -P jq) "\$@"
STUB
chmod +x "$jq_stub_dir/jq"

future_ms=$(( ($(date +%s) + 21600) * 1000 ))
cred_json() {  # cred_json <token>
    jq -cn --arg at "$1" --argjson exp "$future_ms" \
        '{claudeAiOauth: {accessToken: $at, refreshToken: "rt", expiresAt: $exp}}'
}

pod_json='{"metadata":{"name":"stub-pod"},"status":{"phase":"Running","initContainerStatuses":[{"name":"init","state":{"terminated":{"exitCode":0,"reason":"Completed"}}}],"containerStatuses":[{"name":"agent","state":{"running":{"startedAt":"2026-01-01T00:00:00Z"}}}]}}'

# make_run_dir <name> <runner 0|1> [pi]: a run directory shaped as
# cmd_submit leaves it for a claude seat, plain or composed, or for a pi
# seat (no credential to keep, so no keeper).
make_run_dir() {
    local d="$cost_tmp/$1"
    mkdir -p "$d"
    if [[ "${3:-}" == pi ]]; then
        printf 'harness=pi\n' > "$d/run.env"
    else
        cred_json cost-token-0001 > "$d/credentials.json"
        printf 'harness=claude\nCLAUDE_CREDENTIAL_PATH=%s\n' "$d/credentials.json" > "$d/run.env"
    fi
    [[ "$2" == 1 ]] && printf 'RUNNER=1\n' >> "$d/run.env"
    printf '%s\n' "$d"
}

have_pidns=0
unshare -rpf --mount-proc true 2>/dev/null && have_pidns=1

# measure <run_dir> <polls> <keeper 0|1>: sets m_procs, m_kubectl, m_rc.
measure() {
    local rd="$1" ticks="$2" keeper="$3" w="$cost_tmp/m.$RANDOM$RANDOM"
    mkdir -p "$w"
    mkfifo "$w/ready" "$w/go"
    m_rc=0
    # shellcheck disable=SC2016  # expanded by the inner bash
    m_procs="$(W="$w" COST_KEEPER="$keeper" PATH="$stub_dir:$PATH" COST_LOG="$w/kubectl.log" COST_COUNTER="$w/counter" \
        COST_TICKS="$ticks" COST_READY_FIFO="$w/ready" COST_GO_FIFO="$w/go" \
        COST_POD_JSON="$pod_json" FORK_SANDBOX_CONFIG_DIR="$config_dir" \
        unshare -rpf --mount-proc bash -c '
            read -r _ _ _ _ a < /proc/loadavg
            rc=0
            "$@" > "$W/out" 2> "$W/err" < /dev/null || rc=$?
            read -r _ _ _ _ b < /proc/loadavg
            printf "%s %s" "$(( b - a ))" "$rc"' _ \
        "$k8s_sh" wait --branch cost-seat --timeout 3600 --run-dir "$rd" 2>&1)"
    m_rc="${m_procs#* }"; m_procs="${m_procs%% *}"
    m_kubectl="$(wc -l < "$w/kubectl.log")"
    m_out="$(cat "$w/out" 2>/dev/null)"
    m_err="$w/err"
}

# per_poll <label> <run_dir> <keeper 0|1>: sets pp_procs, pp_kubectl (per
# 10s poll).
per_poll() {
    local label="$1" rd="$2" keeper="$3" sp sk lp lk
    measure "$rd" "$COST_SHORT" "$keeper"
    if [[ "$m_rc" != 0 || "$m_out" != 0 ]]; then
        no "$label: a ${COST_SHORT}-poll wait completes" "rc=$m_rc out=$m_out err=$(cat "$m_err")"
        return 1
    fi
    sp="$m_procs" sk="$m_kubectl"
    measure "$rd" "$COST_LONG" "$keeper"
    if [[ "$m_rc" != 0 || "$m_out" != 0 ]]; then
        no "$label: a ${COST_LONG}-poll wait completes" "rc=$m_rc out=$m_out err=$(cat "$m_err")"
        return 1
    fi
    lp="$m_procs" lk="$m_kubectl"
    local n=$(( COST_LONG - COST_SHORT ))
    pp_procs="$(awk -v a="$sp" -v b="$lp" -v n="$n" 'BEGIN { printf "%.1f", (b - a) / n }')"
    pp_kubectl="$(awk -v a="$sk" -v b="$lk" -v n="$n" 'BEGIN { printf "%.1f", (b - a) / n }')"
    printf '  info  %s: %s processes, %s kubectl calls per 10s poll\n' "$label" "$pp_procs" "$pp_kubectl"
}

# Every fixture credential is written here, then left to age: the keeper
# settles on a file only once its ctime is 2s in the past (see
# k8s_claude_keeper_start), as any credential a seat waits on for long is.
rd_pi="$(make_run_dir seat-pi 0 pi)"
rd_plain="$(make_run_dir seat-plain 0)"
rd_composed="$(make_run_dir seat-composed 1)"
rd_same="$(make_run_dir rot-same 0)"
rd_size="$(make_run_dir rot-size 0)"
# A mounted Secret: credentials.json -> ..data/credentials.json, ..data ->
# a timestamped directory the kubelet swaps atomically.
rd_link="$(make_run_dir rot-link 0)"
rd_fail="$(make_run_dir rot-fail 0)"
rd_lc="$(make_run_dir rot-locale 0)"
mkdir "$rd_link/secret" "$rd_link/secret/..v1"
cred_json cost-token-0001 > "$rd_link/secret/..v1/credentials.json"
ln -s ..v1 "$rd_link/secret/..data"
ln -s ..data/credentials.json "$rd_link/secret/credentials.json"
printf 'harness=claude\nCLAUDE_CREDENTIAL_PATH=%s\n' "$rd_link/secret/credentials.json" > "$rd_link/run.env"
sleep 3

printf '== a waiting seat: kubectl calls and processes per poll ==\n'
if (( ! have_pidns )); then
    ok "per-poll cost checks skipped: unprivileged pid namespaces are unavailable here"
else
    for kind in pi plain composed; do
        case "$kind" in
            pi) max_p=$COST_PI_MAX_PROCS want_k=$COST_PLAIN_KUBECTL rd="$rd_pi" keeper=0 ;;
            plain) max_p=$COST_PLAIN_MAX_PROCS want_k=$COST_PLAIN_KUBECTL rd="$rd_plain" keeper=1 ;;
            composed) max_p=$COST_COMPOSED_MAX_PROCS want_k=$COST_COMPOSED_KUBECTL rd="$rd_composed" keeper=1 ;;
        esac
        per_poll "$kind seat" "$rd" "$keeper" || continue
        if awk -v v="$pp_kubectl" -v w="$want_k" 'BEGIN { exit !(v == w) }'; then
            ok "$kind seat: $want_k kubectl calls per poll, no more than before"
        else
            no "$kind seat: $want_k kubectl calls per poll, no more than before" "got $pp_kubectl"
        fi
        if awk -v v="$pp_procs" -v m="$max_p" 'BEGIN { exit !(v <= m) }'; then
            ok "$kind seat: at most $max_p processes per poll"
        else
            no "$kind seat: at most $max_p processes per poll" "got $pp_procs"
        fi
    done
fi

printf '\n== a submit blocked on the namespace quota: processes per blocked poll ==\n'
# The Job controller is refused the agent pod for quota (a FailedCreate
# event) until the virtual clock reaches COST_ROOM_AT; submit polls the pod
# and the events, then waits a K8S_QUOTA_POLL_SECONDS (10s) quota step. `date +%s`
# reads the virtual clock and `sleep N` advances it, so the wait costs no
# wall time. Measured like the poll above: the difference between a run
# blocked for COST_LONG and one blocked for COST_SHORT minutes of
# polls, per poll.
qstub_dir="$cost_tmp/qstubs"; mkdir -p "$qstub_dir"
real_date="$(type -P date)"
cat > "$qstub_dir/kubectl" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$COST_LOG"
read -r clock < "$COST_CLOCK"
case " $* " in
    *" apply "*|*" exec "*) while IFS= read -r _; do :; done ;;
    *" get events "*)
        (( clock >= COST_ROOM_AT )) \
            || printf 'Error creating: pods "stub-agent-x" is forbidden: exceeded quota: fork-sandbox-quota' ;;
    *" get resourcequota "*) printf '9 10' ;;
    *" get pod -l job-name="*" -o name "*) (( clock < COST_ROOM_AT )) || printf 'pod/stub-pod\n' ;;
    *" get "*) printf 'stub-pod\n' ;;
esac
exit 0
STUB
cat > "$qstub_dir/sleep" <<'STUB'
#!/usr/bin/env bash
read -r clock < "$COST_CLOCK"
printf '%s\n' "$(( clock + ${1%%.*} ))" > "$COST_CLOCK"
STUB
cat > "$qstub_dir/date" <<STUB
#!/usr/bin/env bash
if [[ "\$*" == "+%s" ]]; then read -r c < "\$COST_CLOCK"; printf '%s\n' "\$c"; exit 0; fi
exec "$real_date" "\$@"
STUB
cat > "$qstub_dir/git" <<'STUB'
#!/usr/bin/env bash
case " $* " in *" push "*) exit 0 ;; esac
exec /usr/bin/git "$@"
STUB
chmod +x "$qstub_dir/kubectl" "$qstub_dir/sleep" "$qstub_dir/date" "$qstub_dir/git"
proj_dir="$cost_tmp/proj"
git init -q "$proj_dir"
git -C "$proj_dir" -c user.email=t@fork-sandbox.invalid -c user.name=Tester commit -q --allow-empty -m init
printf 'Do the thing.\n' > "$cost_tmp/handoff.md"

# quota_measure <blocked seconds>: sets q_procs, q_rc, q_out.
quota_measure() {
    local w="$cost_tmp/q.$RANDOM$RANDOM" rd
    mkdir -p "$w"
    printf '1000000\n' > "$w/clock"
    # shellcheck disable=SC2016  # expanded by the inner bash
    q_procs="$(W="$w" PATH="$qstub_dir:$PATH" COST_LOG="$w/kubectl.log" COST_CLOCK="$w/clock" \
        COST_ROOM_AT=$(( 1000000 + $1 )) FS_K8S_PUSH_SLOT_DIR="$w/slots" \
        HOME="$w" FORK_SANDBOX_CONFIG_DIR="$config_dir" \
        unshare -rpf --mount-proc bash -c '
            read -r _ _ _ _ a < /proc/loadavg
            rc=0
            "$@" > "$W/out" 2>&1 < /dev/null || rc=$?
            read -r _ _ _ _ b < /proc/loadavg
            printf "%s %s" "$(( b - a ))" "$rc"' _ \
        "$k8s_sh" submit --branch "cost-quota-$1" --model moonshotai/kimi-k3 --harness pi \
        "$proj_dir" "$cost_tmp/handoff.md" 2>&1)"
    q_rc="${q_procs#* }"; q_procs="${q_procs%% *}"
    q_out="$w/out"
    rd="$(sed -n 's/^  run dir:  *//p' "$w/out" | head -1)"
    [[ -n "$rd" && -d "$rd" && "$rd" == /var/tmp/claude-scratch/forks/claude-fork-sandbox.* ]] \
        && rm -rf -- "$rd"
}

if (( ! have_pidns )); then
    ok "quota-wait cost checks skipped: unprivileged pid namespaces are unavailable here"
else
    quota_measure $(( COST_SHORT * 60 ))
    qs="$q_procs" qs_rc="$q_rc"
    quota_measure $(( COST_LONG * 60 ))
    if [[ "$qs_rc" != 0 || "$q_rc" != 0 ]]; then
        no "quota-blocked submits complete" "rc=$qs_rc/$q_rc $(tail -5 "$q_out")"
    elif ! grep -q 'waiting for namespace quota' "$q_out"; then
        no "the submit really waited on the quota" "$(tail -5 "$q_out")"
    else
        # One poll per 10s quota step: 6 a minute.
        q_per="$(awk -v a="$qs" -v b="$q_procs" -v n=$(( (COST_LONG - COST_SHORT) * 6 )) \
            'BEGIN { printf "%.1f", (b - a) / n }')"
        printf '  info  quota-blocked submit: %s processes per 10s poll\n' "$q_per"
        if awk -v v="$q_per" -v m="$COST_QUOTA_MAX_PROCS" 'BEGIN { exit !(v <= m) }'; then
            ok "quota-blocked submit: at most $COST_QUOTA_MAX_PROCS processes per poll"
        else
            no "quota-blocked submit: at most $COST_QUOTA_MAX_PROCS processes per poll" "got $q_per"
        fi
    fi
fi

printf '\n== the keeper picks up a rotated credential on its next tick ==\n'
# keeper_start <run_dir>: launches the wait in the background, stepped by
# hand; opens the FIFOs on fds k_ready/k_go.
keeper_start() {
    local rd="$1"
    k_w="$cost_tmp/k.$RANDOM$RANDOM"
    mkdir -p "$k_w"
    mkfifo "$k_w/ready" "$k_w/go" "$k_w/idle"
    exec {k_ready}<>"$k_w/ready" {k_go}<>"$k_w/go"
    # k_lc, when set, is the keeper's locale.
    env ${k_lc:+LC_ALL="$k_lc"} \
        COST_KEEPER=1 PATH="$jq_stub_dir:$stub_dir:$PATH" COST_JQ_LOG="$k_w/jq.log" \
        COST_JQ_FAIL="$k_w/jq-fail" \
        COST_LOG="$k_w/kubectl.log" COST_DONE="$k_w/done" \
        COST_READY_FIFO="$k_w/ready" COST_GO_FIFO="$k_w/go" COST_IDLE_FIFO="$k_w/idle" \
        COST_CAPTURE="$k_w/capture" COST_POD_JSON="$pod_json" \
        FORK_SANDBOX_CONFIG_DIR="$config_dir" \
        "$k8s_sh" wait --branch cost-keeper --timeout 3600 --run-dir "$rd" \
        > "$k_w/out" 2> "$k_w/err" < /dev/null &
    k_pid=$!
}
# keeper_idle: true once the keeper has finished a tick and is sleeping.
keeper_idle() { read -r -t 20 -u "$k_ready" _; }
# keeper_tick: lets exactly one keeper tick run, and waits for it to end.
keeper_tick() { printf 'g\n' >&"$k_go"; keeper_idle; }
pushes() { grep -c -- "-${k_proxy:-claude}-proxy -- sh -c" "$k_w/kubectl.log" 2>/dev/null || true; }
reads() { grep -c . "$k_w/jq.log" 2>/dev/null || true; }
keeper_stop() {
    : > "$k_w/done"
    printf 'g\n' >&"$k_go"
    wait "$k_pid" 2>/dev/null
    exec {k_ready}>&- {k_go}>&-
}

# rotation_case <label> <run_dir> <cred_path> <rotate-function>
rotation_case() {
    local label="$1" rd="$2" cred="$3" rotate="$4" n0 n1 n2
    keeper_start "$rd"
    if ! keeper_idle; then
        no "$label: the keeper starts" "$(cat "$k_w/err")"
        keeper_stop; return
    fi
    n0="$(pushes)"
    r0="$(reads)"
    keeper_tick
    n1="$(pushes)"
    r1="$(reads)"
    if [[ "$r0" -gt 0 && "$r1" == "$r0" ]]; then
        ok "$label: an idle tick does not re-read an unchanged credential"
    else
        no "$label: an idle tick does not re-read an unchanged credential" "reads before=$r0 after=$r1"
    fi
    "$rotate" "$cred"
    keeper_tick
    n2="$(pushes)"
    if [[ "$n0" == 1 && "$n1" == 1 && "$n2" == 2 ]] \
        && grep -qF 'cost-token-0002' "$k_w/capture"; then
        ok "$label: pushed on the next tick"
    else
        no "$label: pushed on the next tick" \
            "pushes start=$n0 idle=$n1 after=$n2 capture=$(cat "$k_w/capture" 2>/dev/null)"
    fi
    keeper_tick; keeper_tick
    if [[ "$(pushes)" == 2 ]]; then
        ok "$label: no further push while the credential stays put"
    else
        no "$label: no further push while the credential stays put" "pushes=$(pushes)"
    fi
    keeper_stop
}

rotate_same_size() { cred_json cost-token-0002 > "$1"; }
rotate_other_size() { cred_json cost-token-0002-longer-than-before > "$1"; }
rotate_symlink_swap() {
    local dir="${1%/*}"
    mkdir "$dir/..v2"
    cred_json cost-token-0002 > "$dir/..v2/credentials.json"
    touch -r "$dir/..v1/credentials.json" "$dir/..v2/credentials.json"
    ln -s ..v2 "$dir/..data_tmp"
    mv -T "$dir/..data_tmp" "$dir/..data"
}

rotation_case "rewrite in place, same size" "$rd_same" "$rd_same/credentials.json" rotate_same_size
rotation_case "rewrite in place, other size" "$rd_size" "$rd_size/credentials.json" rotate_other_size
rotation_case "mounted Secret symlink swap" "$rd_link" "$rd_link/secret/credentials.json" rotate_symlink_swap

# A read that fails once, on a credential old enough to settle, is
# retried on the next tick rather than settled on as "no token".
keeper_start "$rd_fail"
if ! keeper_idle; then
    no "failed read: the keeper starts" "$(cat "$k_w/err")"
else
    rotate_same_size "$rd_fail/credentials.json"
    sleep 2.2
    : > "$k_w/jq-fail"
    keeper_tick
    f_n1="$(pushes)"
    rm -f -- "$k_w/jq-fail"
    keeper_tick
    if [[ "$f_n1" == 1 && "$(pushes)" == 2 ]] && grep -qF 'cost-token-0002' "$k_w/capture"; then
        ok "failed read: retried and pushed on the next tick"
    else
        no "failed read: retried and pushed on the next tick" "pushes failed=$f_n1 after=$(pushes)"
    fi
fi
keeper_stop

# A locale whose decimal separator is a comma must not defeat the stat
# check (GNU stat localizes %.9Y).
k_lc=""
while read -r l; do
    [[ "$(LC_ALL="$l" locale decimal_point 2>/dev/null)" == , ]] && { k_lc="$l"; break; }
done < <(locale -a 2>/dev/null)
if [[ -z "$k_lc" ]]; then
    ok "comma locale: skipped, no locale with a comma decimal point is installed"
else
    keeper_start "$rd_lc"
    if ! keeper_idle; then
        no "comma locale: the keeper starts" "$(cat "$k_w/err")"
    else
        l_r0="$(reads)"
        keeper_tick; keeper_tick
        if [[ "$l_r0" -gt 0 && "$(reads)" == "$l_r0" ]]; then
            ok "comma locale ($k_lc): an idle tick does not re-read"
        else
            no "comma locale ($k_lc): an idle tick does not re-read" "reads $l_r0 -> $(reads)"
        fi
    fi
    keeper_stop
fi
k_lc=""

printf '\n== the managed codex keeper: reads on change, warns on the clock ==\n'
# codex_auth <file> <token-prefix> <exp>: a codex auth.json whose access
# token is a JWT-shaped string carrying <exp>.
codex_auth() {
    local payload
    payload="$(printf '{"exp":%s}' "$3" | base64 | tr -d '\n=')"
    printf '{"tokens":{"access_token":"%s.%s.sig","account_id":"acct-cost"}}\n' \
        "$2" "$payload" > "$1"
}
rd_codex="$cost_tmp/codex-seat"; mkdir -p "$rd_codex"
# Fresh for 905s from now: still fresh (over the 900s margin) at the
# keeper's first tick, below it a few seconds later with no change to
# the file at all.
codex_auth "$rd_codex/auth.json" cost-codex-0001 "$(( $(date +%s) + 905 ))"
printf 'harness=codex\nCODEX_AUTH_PATH=%s\nCODEX_AUTH_MANAGED=1\n' "$rd_codex/auth.json" \
    > "$rd_codex/run.env"
sleep 2.5
k_proxy=codex
keeper_start "$rd_codex"
if ! keeper_idle; then
    no "codex: the keeper starts" "$(cat "$k_w/err")"
else
    c_r0="$(reads)" c_n0="$(pushes)"
    if [[ "$c_n0" == 1 ]] && ! grep -q 'expires within' "$k_w/err"; then
        ok "codex: pushed once on start, no expiry warning yet"
    else
        no "codex: pushed once on start, no expiry warning yet" "pushes=$c_n0 $(cat "$k_w/err")"
    fi
    # Tick until the clock crosses the margin (at most ~8s).
    for _ in 1 2 3 4 5 6 7 8; do
        grep -q 'expires within' "$k_w/err" && break
        sleep 1
        keeper_tick
    done
    if grep -q 'expires within' "$k_w/err"; then
        ok "codex: the expiry warning still comes on the clock, with no file change"
    else
        no "codex: the expiry warning still comes on the clock, with no file change" "$(cat "$k_w/err")"
    fi
    if [[ "$(reads)" == "$c_r0" ]]; then
        ok "codex: idle ticks do not re-read an unchanged auth file"
    else
        no "codex: idle ticks do not re-read an unchanged auth file" "reads $c_r0 -> $(reads)"
    fi
    codex_auth "$rd_codex/auth.json" cost-codex-0002 "$(( $(date +%s) + 7200 ))"
    keeper_tick
    if [[ "$(pushes)" == 2 ]] && grep -qF 'cost-codex-0002' "$k_w/capture"; then
        ok "codex: a rotated auth file is pushed on the next tick"
    else
        no "codex: a rotated auth file is pushed on the next tick" "pushes=$(pushes)"
    fi
    # A read that fails once on a settled-age file is retried next tick.
    codex_auth "$rd_codex/auth.json" cost-codex-0003 "$(( $(date +%s) + 7200 ))"
    sleep 2.2
    : > "$k_w/jq-fail"
    keeper_tick
    c_n1="$(pushes)"
    rm -f -- "$k_w/jq-fail"
    keeper_tick
    if [[ "$c_n1" == 2 && "$(pushes)" == 3 ]] && grep -qF 'cost-codex-0003' "$k_w/capture"; then
        ok "codex: a failed read is retried and pushed on the next tick"
    else
        no "codex: a failed read is retried and pushed on the next tick" "pushes failed=$c_n1 after=$(pushes)"
    fi
fi
keeper_stop
k_proxy=claude

printf '\n%d ok / %d fail\n' "$pass" "$fail"
(( fail == 0 ))
