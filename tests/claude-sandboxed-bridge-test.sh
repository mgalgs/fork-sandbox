#!/usr/bin/env bash
# claude-sandboxed-bridge-test.sh -- --bridge on claude-sandboxed
#
# Usage: tests/claude-sandboxed-bridge-test.sh
#
# claude-sandboxed --exec passes --bridge SOCKET=PORT through to the backend,
# which is how an agy leg reaches its per-run key proxy. This pins:
#   - --bridge without --exec, and with --unpin-egress, is refused;
#   - a pinned bridge is refused, before anything runs, on a backend that
#     does not declare pinned_bridge=1, and allowed sealed on one;
#   - the backend receives --bridge verbatim, with the network mode the
#     caller chose;
#   - end to end on the real bwrap backend, sealed: the command reaches the
#     socket at the loopback port (skipped when bwrap or socat is missing).

set -uo pipefail

repo_dir="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
client="$repo_dir/scripts/claude-sandboxed"
pass=0; fail=0; tmpdirs=(); pids=()
cleanup() {
    local p d
    for p in "${pids[@]-}"; do [[ -n "$p" ]] && kill "$p" 2>/dev/null; done
    for d in "${tmpdirs[@]-}"; do [[ -n "$d" && -d "$d" ]] && rm -rf -- "$d"; done
}
trap cleanup EXIT
ok() { printf '  ok    %s\n' "$1"; pass=$((pass + 1)); }
no() { printf '  FAIL  %s\n' "$1"; [[ -n "${2:-}" ]] && printf '        %s\n' "$2"; fail=$((fail + 1)); }
skip() { printf '  SKIP  %s\n' "$1"; }
check() { if [[ "$2" == "$3" ]]; then ok "$1"; else no "$1" "expected '$2', got '$3'"; fi; }
contains() { if [[ "$3" == *"$2"* ]]; then ok "$1"; else no "$1" "missing '$2' in: $3"; fi; }
refuses() {
    local label="$1" needle="$2" out rc; shift 2
    out="$("$@" 2>&1)"; rc=$?
    if (( rc != 0 )) && [[ "$out" == *"$needle"* ]]; then ok "$label"; else no "$label" "status $rc: $out"; fi
}

mkdir -p /var/tmp/claude-scratch/forks
work="$(mktemp -d /var/tmp/claude-scratch/cs-bridge-test.XXXXXX)"; tmpdirs+=("$work")
bin="$work/bin"; mkdir "$bin"
argv_log="$work/backend-argv"
# Two stub backends: one that declares pinned bridges and one that predates
# the key. Both record their argv, one per line.
# shellcheck disable=SC2016  # these printfs write a program, unexpanded
for kind in new old; do
    {
        printf '#!/usr/bin/env bash\n'
        printf 'if [[ "${1-}" == --capabilities ]]; then\n'
        printf '    printf "toolchain=host\\n"\n'
        [[ "$kind" == new ]] && printf '    printf "pinned_bridge=1\\n"\n'
        printf '    exit 0\nfi\n'
        printf 'printf "%%s\\n" "$@" > %q\n' "$argv_log"
        printf 'exit 0\n'
    } > "$bin/sandbox-backend-$kind"
    chmod +x "$bin/sandbox-backend-$kind"
done
wd="$work/wd"; mkdir -p "$wd"
sock="$work/sock/service.sock"; mkdir -p "$(dirname "$sock")"

run_client() {
    : > "$argv_log"
    PATH="$bin:$PATH" FORK_SANDBOX_BACKEND="$1" "$client" "${@:2}"
}

printf '== refusals ==\n'
refuses "--bridge without --exec is refused" "only with --exec" \
    run_client new --bridge "$sock=23470" "$wd"
refuses "--bridge with --unpin-egress is refused" "--unpin-egress" \
    run_client new --unpin-egress --bridge "$sock=23470" --exec "$wd" true
refuses "--bridge without a port is refused" "no port" \
    run_client new --bridge "$sock" --exec "$wd" true
refuses "a pinned bridge on a backend without pinned_bridge=1 is refused" \
    "pinned_bridge=1" run_client old --bridge "$sock=23470" --exec "$wd" true
check "the refused backend never ran" "" "$(cat "$argv_log")"

printf '== pass-through ==\n'
if run_client old --seal-egress --bridge "$sock=23470" --exec "$wd" true >/dev/null 2>&1; then
    ok "a sealed bridge needs no pinned_bridge capability"
else
    no "a sealed bridge needs no pinned_bridge capability"
fi
contains "the sealed bridge reaches the backend" $'--bridge\n'"$sock=23470" "$(cat "$argv_log")"
contains "sealed mode is what the backend is asked for" $'--net\nsealed' "$(cat "$argv_log")"
if run_client new --bridge "$sock=23470" --exec "$wd" true >/dev/null 2>&1; then
    ok "a pinned bridge runs on a backend that declares it"
else
    no "a pinned bridge runs on a backend that declares it"
fi
contains "the pinned bridge reaches the backend" $'--bridge\n'"$sock=23470" "$(cat "$argv_log")"
contains "pinned mode is what the backend is asked for" $'--net\npinned' "$(cat "$argv_log")"

printf '== live, bwrap, sealed ==\n'
if command -v bwrap >/dev/null && command -v socat >/dev/null; then
    # shellcheck disable=SC2016  # a program for socat's shell
    socat "UNIX-LISTEN:$sock,fork" SYSTEM:'read l; printf "echo:%s" "$l"' 2>/dev/null & pids+=("$!")
    for _ in {1..100}; do [[ -S "$sock" ]] && break; sleep .02; done
    # shellcheck disable=SC2016  # a program for the sandbox's bash
    out="$(FORK_SANDBOX_BACKEND=bwrap "$client" --seal-egress --bridge "$sock=23471" --exec "$wd" \
        bash -c 'exec 3<>/dev/tcp/127.0.0.1/23471; printf "ping\n" >&3; cat <&3' 2>/dev/null)"
    check "an --exec command reaches the bridged socket" "echo:ping" "$out"
else
    skip "bwrap or socat missing"
fi

printf '\n%d ok / %d fail\n' "$pass" "$fail"
(( fail == 0 ))
