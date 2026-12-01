#!/usr/bin/env bash
# sandbox-backend-bwrap-bridge-test.sh — --bridge on the bwrap backend, live
#
# Usage: tests/sandbox-backend-bwrap-bridge-test.sh
#
# A bridge publishes a host unix socket at 127.0.0.1:PORT inside. It works in
# sealed mode (the one way in) and in pinned mode (where it carries a service
# whose host half holds a credential the sandbox must not -- the agy key
# proxy). This suite pins:
#   - the capability that tells a caller pinned bridges are understood;
#   - unpinned mode refuses a bridge, and a pinned bridge gets the same
#     socket and port checks as a sealed one;
#   - a sealed bridge carries bytes both ways, live;
#   - a pinned bridge does too, live, when this host can run pinned mode at
#     all (pasta needs /dev/net/tun; the half is SKIPPED, and says so, when
#     it cannot).
#
# Needs bwrap and socat for the live halves; each is skipped when missing.

set -uo pipefail

repo_dir="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
backend="$repo_dir/scripts/sandbox-backend-bwrap"
pass=0; fail=0; tmpdirs=(); pids=()
cleanup() {
    local p d
    for p in "${pids[@]-}"; do [[ -n "$p" ]] && kill "$p" 2>/dev/null; done
    for d in "${tmpdirs[@]-}"; do [[ -n "$d" && -d "$d" ]] && rm -rf -- "$d"; done
}
trap cleanup EXIT
ok() { printf '  ok    %s\n' "$1"; pass=$(( pass + 1 )); }
no() { printf '  FAIL  %s\n' "$1"; [[ -n "${2:-}" ]] && printf '        %s\n' "$2"; fail=$(( fail + 1 )); }
skip() { printf '  SKIP  %s\n' "$1"; }
check() { if [[ "$2" == "$3" ]]; then ok "$1"; else no "$1" "expected '$2', got '$3'"; fi; }
refuses() {
    local label="$1" needle="$2" out rc; shift 2
    out="$("$@" 2>&1)"; rc=$?
    if (( rc != 0 )) && [[ "$out" == *"$needle"* ]]; then ok "$label"; else no "$label" "status $rc: $out"; fi
}

mkdir -p /var/tmp/claude-scratch
w="$(mktemp -d /var/tmp/claude-scratch/bwrap-bridge-test.XXXXXX)"; tmpdirs+=("$w")
sockdir="$(mktemp -d /var/tmp/claude-scratch/bwrap-bridge-sock.XXXXXX)"; tmpdirs+=("$sockdir")
sock="$sockdir/service.sock"

printf '== capabilities and validation ==\n'
check "capabilities declare pinned bridges" 1 \
    "$("$backend" --capabilities | sed -n 's/^pinned_bridge=//p')"
# The lib reads it; a backend that does not say so gets sealed-only bridges.
# shellcheck source-path=SCRIPTDIR/../scripts
# shellcheck source=../scripts/fork-sandbox-lib.sh
# shellcheck disable=SC1091  # plain shellcheck cannot follow it; use -x
source "$repo_dir/scripts/fork-sandbox-lib.sh"
fs_backend_capabilities "$backend"
check "the lib reads pinned_bridge=1" 1 "$FS_BACKEND_PINNED_BRIDGE"
printf '#!/bin/sh\necho toolchain=host\n' > "$w/old-backend"; chmod +x "$w/old-backend"
fs_backend_capabilities "$w/old-backend"
check "a backend that does not declare it is sealed-only" 0 "$FS_BACKEND_PINNED_BRIDGE"
refuses "unpinned refuses a bridge" "not unpinned" \
    "$backend" --workdir "$w" --net unpinned --bridge "$sock=23460" -- true
if command -v pasta >/dev/null; then
    refuses "a pinned bridge checks its socket like a sealed one" "not a unix socket" \
        "$backend" --workdir "$w" --net pinned --bridge /definitely/missing=23460 -- true
else
    skip "pinned validation: pasta missing"
fi

if ! command -v bwrap >/dev/null || ! command -v socat >/dev/null; then
    skip "live bridges: bwrap or socat missing"
    printf '\n%d ok / %d fail\n' "$pass" "$fail"
    (( fail == 0 )); exit
fi

# shellcheck disable=SC2016  # a program for socat's shell
socat "UNIX-LISTEN:$sock,fork" SYSTEM:'read l; printf "echo:%s" "$l"' 2>/dev/null & pids+=("$!")
for _ in {1..100}; do [[ -S "$sock" ]] && break; sleep .02; done

if command -v pasta >/dev/null; then
    refuses "a pinned bridge refuses a privileged port" privileged \
        "$backend" --workdir "$w" --net pinned --bridge "$sock=80" -- true
fi

printf '== live ==\n'
# shellcheck disable=SC2016  # a program for the sandbox's bash
probe='exec 3<>/dev/tcp/127.0.0.1/23461; printf "ping\n" >&3; cat <&3'
out="$("$backend" --workdir "$w" --net sealed --bridge "$sock=23461" -- bash -c "$probe" 2>/dev/null)"
check "a sealed bridge carries bytes both ways" "echo:ping" "$out"

# Can this host run pinned mode at all? pasta needs a tun device, which a
# nested sandbox often lacks.
if command -v pasta >/dev/null \
    && "$backend" --workdir "$w" --net pinned -- true >/dev/null 2>&1; then
    out="$("$backend" --workdir "$w" --net pinned --bridge "$sock=23461" -- bash -c "$probe" 2>/dev/null)"
    check "a pinned bridge carries bytes both ways" "echo:ping" "$out"
else
    skip "pinned bridge, live: this host cannot run pinned mode (pasta/tun)"
fi

printf '\n%d ok / %d fail\n' "$pass" "$fail"
(( fail == 0 ))
