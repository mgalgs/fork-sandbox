#!/usr/bin/env bash
set -uo pipefail

repo_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
backend="$repo_dir/scripts/sandbox-backend-container"
pass=0; fail=0; tmpdirs=(); pids=()
cleanup() { local p d; for p in "${pids[@]-}"; do kill "$p" 2>/dev/null || true; done; for d in "${tmpdirs[@]-}"; do [[ -d "$d" ]] && rm -rf -- "$d"; done; }
trap cleanup EXIT
ok() { printf '  ok    %s\n' "$1"; pass=$((pass + 1)); }
no() { printf '  FAIL  %s\n' "$1"; [[ -z "${2:-}" ]] || printf '        %s\n' "$2"; fail=$((fail + 1)); }
check() { if [[ "$2" == "$3" ]]; then ok "$1"; else no "$1" "expected '$2', got '$3'"; fi; }
refuses() {
    local label="$1" needle="$2" out rc; shift 2
    out="$("$@" 2>&1)"; rc=$?
    if (( rc != 0 )) && [[ "$out" == *"$needle"* ]]; then ok "$label"; else no "$label" "status $rc: $out"; fi
}
# mktemp -d only; registration is the caller's job. A helper that both prints
# a path for capture (`x="$(newdir)"`) and appends to tmpdirs internally
# would do that append inside the command-substitution subshell, where it
# never reaches the parent shell's array -- silently defeating the very
# cleanup it looks like it provides.
newdir() { mktemp -d; }

printf '== validation (no runtime required) ==\n'
w="$(newdir)"; tmpdirs+=("$w"); image=x
refuses "requires workdir" workdir "$backend" --net sealed --image "$image" -- true
refuses "requires network mode" net "$backend" --workdir "$w" --image "$image" -- true
refuses "validates network mode" bogus "$backend" --workdir "$w" --net bogus --image "$image" -- true
refuses "refuses system workdir" refusing "$backend" --workdir /etc --net sealed --image "$image" -- true
refuses "refuses writable system bind" refusing "$backend" --workdir "$w" --net sealed --image "$image" --bind-rw /etc -- true
refuses "requires absolute remap" absolute "$backend" --workdir "$w" --net sealed --image "$image" --bind-ro-at "$w" relative -- true
refuses "rejects remap dot-dot" component "$backend" --workdir "$w" --net sealed --image "$image" --bind-ro-at "$w" /tmp/../etc -- true
refuses "rejects malformed setenv" NAME=VALUE "$backend" --workdir "$w" --net sealed --image "$image" --setenv BROKEN -- true
refuses "hosts alias rejects newline" "DNS hostname" "$backend" --workdir "$w" --net sealed --image "$image" --hosts-alias $'gateway.example\ninjected.invalid' -- true
refuses "hosts alias rejects leading hyphen" "DNS hostname" "$backend" --workdir "$w" --net sealed --image "$image" --hosts-alias -gateway.example -- true
refuses "hosts alias rejects space" "DNS hostname" "$backend" --workdir "$w" --net sealed --image "$image" --hosts-alias 'gateway example' -- true
long_alias="$(printf 'a%.0s' {1..254})"
refuses "hosts alias rejects overlong name" "DNS hostname" "$backend" --workdir "$w" --net sealed --image "$image" --hosts-alias "$long_alias" -- true
refuses "bridge requires port" "no port" "$backend" --workdir "$w" --net sealed --image "$image" --bridge /tmp/x -- true
refuses "bridge rejects missing socket" "not a unix socket" "$backend" --workdir "$w" --net sealed --image "$image" --bridge /definitely/missing=3000 -- true
refuses "bridge refused unpinned" "not unpinned" "$backend" --workdir "$w" --net unpinned --image "$image" --bridge /definitely/missing=3000 -- true
# Pinned bridges are allowed (a per-run credential proxy rides one), so a
# pinned bridge gets as far as the same socket check a sealed one does.
refuses "pinned bridge checks its socket" "not a unix socket" "$backend" --workdir "$w" --net pinned --image "$image" --bridge /definitely/missing=3000 -- true
check "capabilities declare pinned bridges" 1 "$("$backend" --capabilities | sed -n 's/^pinned_bridge=//p')"
refuses "requires command" "no command" "$backend" --workdir "$w" --net sealed --image "$image" --
refuses "rejects unknown option" unknown "$backend" --wat -- true
refuses "requires image" image env -u FORK_SANDBOX_CONTAINER_IMAGE "$backend" --workdir "$w" --net sealed -- true
comma_dir="$(newdir),comma"; mv "${comma_dir%,comma}" "$comma_dir"; tmpdirs+=("$comma_dir")
refuses "rejects comma in mount path" comma "$backend" --workdir "$comma_dir" --net sealed --image "$image" -- true

# A live unix socket is needed to reach port and duplicate-port validation.
sockdir="$(newdir)"; tmpdirs+=("$sockdir"); sock="$sockdir/service.sock"
python3 - "$sock" <<'PY' &
import socket, sys, time
s = socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); s.listen(); time.sleep(30)
PY
pids+=("$!")
for _ in {1..50}; do [[ -S "$sock" ]] && break; sleep .02; done
refuses "bridge rejects privileged port" privileged "$backend" --workdir "$w" --net sealed --image "$image" --bridge "$sock=80" -- true
refuses "pinned bridge rejects privileged port" privileged "$backend" --workdir "$w" --net pinned --image "$image" --bridge "$sock=80" -- true
refuses "bridge rejects duplicate port" "two --bridge" "$backend" --workdir "$w" --net sealed --image "$image" --bridge "$sock=3000" --bridge "$sock=3000" -- true
comma_sockdir="$(newdir),comma"; mv "${comma_sockdir%,comma}" "$comma_sockdir"; tmpdirs+=("$comma_sockdir"); comma_sock="$comma_sockdir/service.sock"
python3 - "$comma_sock" <<'PY' &
import socket, sys, time
s = socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); s.listen(); time.sleep(30)
PY
pids+=("$!"); for _ in {1..50}; do [[ -S "$comma_sock" ]] && break; sleep .02; done
refuses "rejects comma in generated bridge mount" comma "$backend" --workdir "$w" --net sealed --image "$image" --bridge "$comma_sock=3001" -- true

# A comma in the socket's own FILENAME leaves the mounted directory clean, so
# the mount check above passes it -- but socat reads the comma in its
# UNIX-CONNECT: address as an option separator. That was the one bridge input
# that failed OPEN: socat binds its TCP listener anyway, the readiness probe
# passes, the gate releases, and the command runs behind a relay that can
# never carry a byte.
comma_name_sock="$(newdir)/a,b.sock"; tmpdirs+=("$(dirname "$comma_name_sock")")
python3 - "$comma_name_sock" <<'PY' &
import socket, sys
s = socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); s.listen(5)
while True:
    c, _ = s.accept(); c.close()
PY
pids+=("$!"); for _ in {1..50}; do [[ -S "$comma_name_sock" ]] && break; sleep .02; done
refuses "rejects comma in the bridge socket filename" comma "$backend" --workdir "$w" --net sealed --image "$image" --bridge "$comma_name_sock=3002" -- true

# is_refused_work_dir runs on realpaths, which macOS spells under /private.
# Extracted and called directly, so these cases run on any host.
eval "$(sed -n '/^is_refused_work_dir() {/,/^}/p' "$backend")"
refused_case() { # label, path, want (refused|allowed), HOME
    local got=allowed
    HOME="$4" is_refused_work_dir "$2" && got=refused
    check "$1" "$3" "$got"
}
refused_case "/private/etc is refused" /private/etc refused /home/u
refused_case "/private/var/tmp is refused" /private/var/tmp refused /home/u
refused_case "/private itself is refused" /private refused /home/u
refused_case "a run clone under /private is allowed" /private/var/tmp/claude-scratch/forks/claude-fork-sandbox.x/clone/r allowed /home/u
refused_case "a HOME spelled under /private is refused" /private/var/root refused /private/var/root
refused_case "a plain project dir is allowed" /home/u/src/r allowed /home/u

printf '\n== Darwin pin route program (no runtime required) ==\n'
# The Darwin branch only runs on a Mac, which is why it has never executed in
# any test. It does not need a Mac to run, though: every input it reads comes
# from a command on PATH, so stubbing `uname`, `route`, `netstat` and
# `ifconfig`, plus a fake container CLI that records the route program instead
# of running it, drives the real code path on any host.
#
# The fixture below is REPRESENTATIVE, not captured from a Mac -- so the
# assertions deliberately test properties that hold whatever a real routing
# table looks like, rather than an exact expected string. Asserting an exact
# program against an invented fixture would only prove the code matches the
# guess. In particular, "every blackhole operand carries a prefix length"
# catches the whole class of mis-parses without anyone having to predict which
# one macOS produces.
#
# Every address here is from the RFC 5737 documentation ranges rather than a
# private range, so the fixture cannot be mistaken for anyone's real network.
dwn="$(newdir)"; tmpdirs+=("$dwn")
mkdir -p "$dwn/bin" "$dwn/work"
cat > "$dwn/bin/uname" <<'EOF'
#!/bin/sh
[ "$1" = "-s" ] && { echo Darwin; exit 0; }
exec /usr/bin/uname "$@"
EOF
cat > "$dwn/bin/route" <<'EOF'
#!/bin/sh
cat <<'OUT'
   route to: default
destination: default
       mask: default
    gateway: 192.0.2.1
  interface: en0
      flags: <UP,GATEWAY,DONE,STATIC,PRCLONING,GLOBAL>
OUT
EOF
# macOS netstat abbreviates classful destinations (no /len) and prints an
# Expire column, so $NF is not always the interface. Both are in the fixture
# on purpose: they are the two things most likely to trip the parser.
cat > "$dwn/bin/netstat" <<'EOF'
#!/bin/sh
cat <<'OUT'
Routing tables

Internet:
Destination        Gateway            Flags        Netif Expire
default            192.0.2.1          UGScg          en0
127                127.0.0.1          UCS            lo0
192.0.2            link#15            UCS            en0      !
192.0.2.1/32       link#15            UCS            en0
198.51.100/24      link#22            UCS         utun4
100.64.0.0/10      link#22            UCS         utun4
OUT
EOF
cat > "$dwn/bin/ifconfig" <<'EOF'
#!/bin/sh
cat <<'OUT'
en0: flags=8863<UP,BROADCAST,SMART,RUNNING,SIMPLEX,MULTICAST> mtu 1500
	inet 192.0.2.198 netmask 0xffffff00 broadcast 192.0.2.255
OUT
EOF
cat > "$dwn/bin/fakecli" <<EOF
#!/usr/bin/env bash
# Records the pin helper's route program, fakes everything else.
case "\$1 \$2" in
  "network create") echo fake-net; exit 0 ;;
  "network inspect") case "\$*" in *Gateway*) echo 203.0.113.1 ;; *Subnet*) echo 203.0.113.0/24 ;; esac; exit 0 ;;
  "network rm") exit 0 ;;
esac
case "\$1" in
  create) echo fake-container; exit 0 ;;
  start)  exit 0 ;;
  wait)   echo 0; exit 0 ;;
  rm)     exit 0 ;;
  inspect) echo 2026-01-01T00:00:00Z; exit 0 ;;
  run)
    for a in "\$@"; do prev_is_c=\${is_c:-0}; done
    # the pin helper is the only 'run' carrying --cap-add=NET_ADMIN
    if [[ "\$*" == *NET_ADMIN* ]]; then
      prog=""; while (( \$# )); do [[ "\$1" == "-c" ]] && { prog="\$2"; break; }; shift; done
      printf '%s' "\$prog" > "$dwn/routes.txt"
    fi
    exit 0 ;;
esac
exit 0
EOF
chmod +x "$dwn/bin/"*
rm -f "$dwn/routes.txt"
PATH="$dwn/bin:$PATH" FORK_SANDBOX_CONTAINER_CLI="$dwn/bin/fakecli" \
    "$backend" --workdir "$dwn/work" --net pinned --image fake -- true >/dev/null 2>&1
if [[ ! -s "$dwn/routes.txt" ]]; then
    no "Darwin branch generates a route program" "no program captured"
else
    ok "Darwin branch generates a route program"
    dprog="$(cat "$dwn/routes.txt")"
    case "$dprog" in "set -e;"*) ok "Darwin program is prefixed with set -e" ;;
        *) no "Darwin program is prefixed with set -e" "$dprog" ;; esac
    case "$dprog" in *"; ip route add blackhole 169.254.0.0/16") ok "Darwin sentinel is installed last" ;;
        *) no "Darwin sentinel is installed last" "tail: ${dprog##*;}" ;; esac
    case "$dprog" in *"ip route replace blackhole 203.0.113.1/32"*) ok "Darwin blackholes the gateway /32" ;;
        *) no "Darwin blackholes the gateway /32" "$dprog" ;; esac
    if [[ "$dprog" == *"blackhole 203.0.113.0/24"* ]]; then
        no "Darwin never blackholes the container subnet" "$dprog"
    else ok "Darwin never blackholes the container subnet"; fi
    # The class-catching assertion, and the reason it is about the slash
    # rather than about the address. iproute2 is lenient in two different
    # ways, and only one of them is safe:
    #
    #   - An abbreviated prefix WITH a length -- three octets and /24, say --
    #     expands to the network you meant. macOS netstat prints destinations
    #     in exactly that form, so those must be allowed through.
    #   - An operand with NO length is also accepted, and silently becomes a
    #     single /32 host route instead of the network. A denial that looks
    #     installed and covers one address out of the whole prefix is the
    #     dangerous outcome, and it is silent.
    #
    # Requiring the slash separates the two, and it catches the whole
    # mis-parse class without predicting which form macOS emits.
    bad=""
    while read -r op; do
        [[ -n "$op" ]] || continue
        [[ "$op" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){0,3}/[0-9]{1,2}$ ]] || bad+="$op "
    done < <(printf '%s' "$dprog" | tr ';' '\n' | awk '/ip route (add|replace) blackhole /{print $NF}' | grep -v '^default$')
    if [[ -z "$bad" ]]; then ok "Darwin blackhole operands all carry a prefix length"
    else no "Darwin blackhole operands all carry a prefix length" "no prefix length: $bad"; fi
    # NOT covered, and the reason this harness exists rather than a claim of
    # correctness: whether the LAN-restore loop actually restores the LAN on a
    # Mac. With the fixture above it restores only the router's own /32, never
    # the surrounding LAN network, because that loop filters on `$1 ~ /\//` and
    # on `$NF == dev` -- and macOS netstat prints an abbreviated destination
    # with no prefix length for a classful network, and an Expire column that
    # makes $NF `!` rather than the interface. A real Mac's LAN sits in one of
    # the three private ranges the fixed denials already cover, so if both of
    # those hold there, nothing punches it back through and pinned mode reaches
    # the router but no other LAN host -- contradicting guarantee 3's "it does
    # reach the host's LAN". (The fixture's own LAN is a documentation range,
    # outside those denials, so the effect is not visible here; only the
    # restore loop's output is.)
    #
    # That is fail-closed, so it is a functional divergence rather than a hole
    # -- and it is unconfirmed, because the fixture is representative rather
    # than captured. Anyone with a Mac can settle it in one step: replace the
    # netstat and ifconfig stubs above with real output from that machine and
    # re-run. Until someone does, the script header's "the Darwin routing
    # branch itself remains unverified" is the honest statement.
fi

# The pin helper joins the container's network namespace, which exists only
# once the container is RUNNING. Start runs in the background, so a container
# slow to start (many mounts) used to lose the race and fail the helper with
# "cannot join network namespace of a non running container".
cat > "$dwn/bin/slowcli" <<EOF
#!/usr/bin/env bash
case "\$1 \$2" in
  "network create") echo fake-net; exit 0 ;;
  "network inspect") case "\$*" in *Gateway*) echo 203.0.113.1 ;; *Subnet*) echo 203.0.113.0/24 ;; esac; exit 0 ;;
  "network rm") exit 0 ;;
esac
case "\$1" in
  create) echo fake-container; exit 0 ;;
  start)  sleep 0.5; touch "$dwn/running"; sleep 1; exit 0 ;;
  wait)   echo 0; exit 0 ;;
  rm)     exit 0 ;;
  inspect) case "\$*" in *State.Running*) [[ -e "$dwn/running" ]] && echo true || echo false ;; *) echo 2026-01-01T00:00:00Z ;; esac; exit 0 ;;
  run)
    if [[ "\$*" == *NET_ADMIN* && ! -e "$dwn/running" ]]; then
      echo "Error response from daemon: cannot join network namespace of a non running container" >&2; exit 125
    fi
    exit 0 ;;
esac
exit 0
EOF
chmod +x "$dwn/bin/slowcli"
rm -f "$dwn/running"
if PATH="$dwn/bin:$PATH" FORK_SANDBOX_CONTAINER_CLI="$dwn/bin/slowcli" \
    "$backend" --workdir "$dwn/work-slow" --net pinned --image fake -- true >/dev/null 2>"$dwn/slow.err"; then
    ok "pin helper waits for a slow-starting container"
else
    no "pin helper waits for a slow-starting container" "$(cat "$dwn/slow.err")"
fi

# A failing pin helper must say so on stderr. The stdin probe used to be
# `exec 3< /dev/stdin 2>/dev/null`, and exec with no command keeps every
# redirection, so stderr went to /dev/null for the rest of the script. The
# run gets an openable stdin so the probe's first branch is the one taken.
cat > "$dwn/bin/failcli" <<'EOF'
#!/usr/bin/env bash
case "$1 $2" in
  "network create") echo fake-net; exit 0 ;;
  "network inspect") case "$*" in *Gateway*) echo 203.0.113.1 ;; *Subnet*) echo 203.0.113.0/24 ;; esac; exit 0 ;;
  "network rm") exit 0 ;;
esac
case "$1" in
  create) echo fake-container; exit 0 ;;
  start)  sleep 1; exit 0 ;;
  wait)   echo 0; exit 0 ;;
  rm)     exit 0 ;;
  inspect) case "$*" in *State.Running*) echo true ;; *) echo 2026-01-01T00:00:00Z ;; esac; exit 0 ;;
  run) [[ "$*" == *NET_ADMIN* ]] && { echo "pin refused by fake" >&2; exit 125; }; exit 0 ;;
esac
exit 0
EOF
chmod +x "$dwn/bin/failcli"
if PATH="$dwn/bin:$PATH" FORK_SANDBOX_CONTAINER_CLI="$dwn/bin/failcli" \
    "$backend" --workdir "$dwn/work-fail" --net pinned --image fake -- true </dev/null >/dev/null 2>"$dwn/fail.err"; then
    no "a failing pin helper fails the run" "exit 0"
else
    ok "a failing pin helper fails the run"
fi
contains_err="$(cat "$dwn/fail.err")"
case "$contains_err" in *"pin helper failed"*) ok "a failing pin helper is reported on stderr" ;;
    *) no "a failing pin helper is reported on stderr" "$contains_err" ;; esac

# shellcheck disable=SC2016  # a section header, not an expansion
printf '\n== scratch root (disk-backed /tmp and $HOME) ==\n'
# Static check first, independent of any runtime: neither literal --tmpfs
# spelling this file used before may remain, since a stray one would
# silently put RAM back under /tmp or $HOME.
# shellcheck disable=SC2016  # the pattern, not this script's own $HOME
if grep -qE -- '--tmpfs "/tmp|--tmpfs "\$HOME' "$backend"; then
    no "no --tmpfs /tmp or --tmpfs \$HOME remains"
else
    ok "no --tmpfs /tmp or --tmpfs \$HOME remains"
fi

# A fake CLI that records the `create` argv and, for every bind mount it is
# given, the SOURCE directory's own mode -- so the scratch root's mode
# (0700, from mktemp) is visible without a real daemon to stat inside a
# container. Everything else fakes just enough to let the backend finish.
cat > "$dwn/bin/scratchcli" <<EOF
#!/usr/bin/env bash
case "\$1" in
  create)
    printf '%s\n' "\$@" > "$dwn/scratch-create-argv.txt"
    : > "$dwn/scratch-modes.txt"
    for a in "\$@"; do
        case "\$a" in
            type=bind,src=*,dst=/tmp|type=bind,src=*,dst=$HOME)
                src="\${a#type=bind,src=}"; src="\${src%%,*}"
                stat -c '%a' "\$src" >> "$dwn/scratch-modes.txt" 2>/dev/null
                ;;
        esac
    done
    echo fake-container; exit 0 ;;
  start) exit 0 ;;
  wait) echo 0; exit 0 ;;
  rm) exit 0 ;;
  inspect) echo 2026-01-01T00:00:00Z; exit 0 ;;
  network)
    case "\$2" in create) echo fake-net; exit 0 ;; rm) exit 0 ;; esac ;;
esac
exit 0
EOF
chmod +x "$dwn/bin/scratchcli"
scratch_rd="$(newdir)"; tmpdirs+=("$scratch_rd")
scratch_w="$(newdir)"; tmpdirs+=("$scratch_w")
rm -f "$dwn/scratch-create-argv.txt" "$dwn/scratch-modes.txt"
PATH="$dwn/bin:$PATH" FORK_SANDBOX_CONTAINER_CLI="$dwn/bin/scratchcli" \
    "$backend" --workdir "$scratch_w" --run-dir "$scratch_rd" --net sealed --image fake -- true >/dev/null 2>&1

create_argv="$(cat "$dwn/scratch-create-argv.txt" 2>/dev/null || true)"
if [[ "$create_argv" == *"--mount"*"dst=/tmp"* && "$create_argv" == *"--mount"*"dst=$HOME"* ]]; then
    ok "create argv binds a scratch mount at /tmp and \$HOME"
else
    no "create argv binds a scratch mount at /tmp and \$HOME" "$create_argv"
fi
if [[ "$create_argv" == *"--tmpfs"* ]]; then
    no "create argv carries no --tmpfs" "$create_argv"
else
    ok "create argv carries no --tmpfs"
fi
modes="$(cat "$dwn/scratch-modes.txt" 2>/dev/null || true)"
check "scratch mount sources are mode 0700" "$(printf '700\n700')" "$modes"
check "--run-dir leaves nothing behind after the run" "" "$(ls -A "$scratch_rd")"

# A bind whose destination lies under /tmp or $HOME needs a mountpoint inside
# the scratch root. The runtime would make it as root, leaving the caller a
# directory it cannot remove, so the backend must create it first. This fake
# CLI reports, at create time, what already exists in the scratch sources.
cat > "$dwn/bin/mpcli" <<EOF
#!/usr/bin/env bash
case "\$1" in
  create)
    : > "$dwn/mp.txt"
    for a in "\$@"; do
        case "\$a" in
            type=bind,src=*,dst=/tmp) t="\${a#type=bind,src=}"; t="\${t%%,*}" ;;
            type=bind,src=*,dst=$HOME) h="\${a#type=bind,src=}"; h="\${h%%,*}" ;;
        esac
    done
    { [[ -d "\$t/fs-mp/dir" && -O "\$t/fs-mp/dir" ]] && echo tmp-dir
      [[ -f "\$t/fs-mp/file" && -O "\$t/fs-mp/file" ]] && echo tmp-file
      [[ -d "\$h/.fs-mp/dir" && -O "\$h/.fs-mp/dir" ]] && echo home-dir; } >> "$dwn/mp.txt"
    echo fake-container; exit 0 ;;
  start) exit 0 ;;
  wait) echo 0; exit 0 ;;
  rm) exit 0 ;;
  inspect) echo 2026-01-01T00:00:00Z; exit 0 ;;
  network)
    case "\$2" in create) echo fake-net; exit 0 ;; rm) exit 0 ;; esac ;;
esac
exit 0
EOF
chmod +x "$dwn/bin/mpcli"
mp_src="$(newdir)"; tmpdirs+=("$mp_src")
printf 'x\n' > "$mp_src/f"
mp_w="$(newdir)"; tmpdirs+=("$mp_w")
rm -f "$dwn/mp.txt"
PATH="$dwn/bin:$PATH" FORK_SANDBOX_CONTAINER_CLI="$dwn/bin/mpcli" \
    "$backend" --workdir "$mp_w" --net sealed --image fake \
    --bind-ro-at "$mp_src" /tmp/fs-mp/dir \
    --bind-ro-at "$mp_src/f" /tmp/fs-mp/file \
    --bind-ro-at "$mp_src" "$HOME/.fs-mp/dir" \
    -- true >/dev/null 2>&1
check "mountpoints under /tmp and \$HOME are pre-created, caller-owned" \
    "$(printf 'tmp-dir\ntmp-file\nhome-dir')" "$(cat "$dwn/mp.txt" 2>/dev/null || true)"

# Two invocations must not share a root: each --run-dir gets its own
# scratch mount source, the same property the bwrap suite checks by
# planting a marker in $HOME across two real runs.
extract_scratch_src() {
    printf '%s\n' "$1" | grep -F ",dst=$HOME" | head -1 | sed -E 's/^type=bind,src=([^,]+),.*/\1/'
}
run1_rd="$(newdir)"; tmpdirs+=("$run1_rd")
run1_w="$(newdir)"; tmpdirs+=("$run1_w")
rm -f "$dwn/scratch-create-argv.txt"
PATH="$dwn/bin:$PATH" FORK_SANDBOX_CONTAINER_CLI="$dwn/bin/scratchcli" \
    "$backend" --workdir "$run1_w" --run-dir "$run1_rd" --net sealed --image fake -- true >/dev/null 2>&1
src1="$(extract_scratch_src "$(cat "$dwn/scratch-create-argv.txt" 2>/dev/null || true)")"
run2_rd="$(newdir)"; tmpdirs+=("$run2_rd")
run2_w="$(newdir)"; tmpdirs+=("$run2_w")
rm -f "$dwn/scratch-create-argv.txt"
PATH="$dwn/bin:$PATH" FORK_SANDBOX_CONTAINER_CLI="$dwn/bin/scratchcli" \
    "$backend" --workdir "$run2_w" --run-dir "$run2_rd" --net sealed --image fake -- true >/dev/null 2>&1
src2="$(extract_scratch_src "$(cat "$dwn/scratch-create-argv.txt" 2>/dev/null || true)")"
if [[ -n "$src1" && -n "$src2" && "$src1" != "$src2" ]]; then
    ok "two invocations get different scratch roots"
else
    no "two invocations get different scratch roots" "src1=$src1 src2=$src2"
fi

# Cleanup is a trap, not a success-path step, so it must run when the
# sandboxed command itself fails too -- the same case the bwrap suite
# checks with `exit 7`. This fake CLI's `wait` reports that exit code.
cat > "$dwn/bin/scratchcli-fail" <<EOF
#!/usr/bin/env bash
case "\$1" in
  create) echo fake-container; exit 0 ;;
  start) exit 0 ;;
  wait) echo 7; exit 0 ;;
  rm) exit 0 ;;
  inspect) echo 2026-01-01T00:00:00Z; exit 0 ;;
  network)
    case "\$2" in create) echo fake-net; exit 0 ;; rm) exit 0 ;; esac ;;
esac
exit 0
EOF
chmod +x "$dwn/bin/scratchcli-fail"
fail_rd="$(newdir)"; tmpdirs+=("$fail_rd")
fail_w="$(newdir)"; tmpdirs+=("$fail_w")
PATH="$dwn/bin:$PATH" FORK_SANDBOX_CONTAINER_CLI="$dwn/bin/scratchcli-fail" \
    "$backend" --workdir "$fail_w" --run-dir "$fail_rd" --net sealed --image fake -- true >/dev/null 2>&1
rc=$?
check "the failing command's exit code still comes back" "7" "$rc"
check "--run-dir leaves nothing behind after a failing command" "" "$(ls -A "$fail_rd")"

# A build tool's own cache (Go's module cache under $HOME is the standard
# example) is routinely written read-only. On the old tmpfs that never
# mattered -- unmounting discarded it regardless -- but a plain rm -rf on
# disk stops at the first read-only directory and leaves the rest behind.
# This fake CLI's `create` writes one into the $HOME scratch mount's source
# before the backend's own cleanup runs, the same point a real container
# would have written to it.
cat > "$dwn/bin/scratchcli-ro" <<EOF
#!/usr/bin/env bash
case "\$1" in
  create)
    for a in "\$@"; do
        case "\$a" in
            type=bind,src=*,dst=$HOME)
                src="\${a#type=bind,src=}"; src="\${src%%,*}"
                mkdir -p "\$src/go/pkg/mod/x"
                echo f > "\$src/go/pkg/mod/x/f"
                chmod -R a-w "\$src/go/pkg/mod"
                ;;
        esac
    done
    echo fake-container; exit 0 ;;
  start) exit 0 ;;
  wait) echo 0; exit 0 ;;
  rm) exit 0 ;;
  inspect) echo 2026-01-01T00:00:00Z; exit 0 ;;
  network)
    case "\$2" in create) echo fake-net; exit 0 ;; rm) exit 0 ;; esac ;;
esac
exit 0
EOF
chmod +x "$dwn/bin/scratchcli-ro"
ro_rd="$(newdir)"; tmpdirs+=("$ro_rd")
ro_w="$(newdir)"; tmpdirs+=("$ro_w")
PATH="$dwn/bin:$PATH" FORK_SANDBOX_CONTAINER_CLI="$dwn/bin/scratchcli-ro" \
    "$backend" --workdir "$ro_w" --run-dir "$ro_rd" --net sealed --image fake -- true >/dev/null 2>&1
check "--run-dir leaves nothing behind after a read-only subtree" "" "$(ls -A "$ro_rd")"

printf '\n== runtime integration ==\n'
runtime="${FORK_SANDBOX_CONTAINER_CLI:-docker}"
if ! command -v "$runtime" >/dev/null 2>&1 || ! "$runtime" info >/dev/null 2>&1; then
    printf '  SKIP  runtime unavailable; validation half only\n'
else
    image="fork-sandbox-container-test:$RANDOM-$$"
    if ! "$runtime" build -t "$image" "$repo_dir/tests/container-backend-image" >/dev/null; then
        printf '  SKIP  test image build failed (the machine may be offline)\n'
    else
        run() { FORK_SANDBOX_CONTAINER_CLI="$runtime" "$backend" --image "$image" "$@"; }
        rw="$(newdir)"; tmpdirs+=("$rw"); ro="$(newdir)"; tmpdirs+=("$ro"); printf 'readable\n' >"$ro/file"
        # shellcheck disable=SC2016  # expanded by bash inside the container
        out="$(run --workdir "$rw" --net sealed -- bash -c 'printf "%s|" "$HOME"; find "$HOME" -mindepth 1 -print -quit')"
        check "HOME path and emptiness" "$HOME|" "$out"
        # On macOS mktemp returns /var/folders/..., whose realpath is
        # /private/var/folders/...; the short spelling must resolve inside the
        # container too. On Linux the two spellings are the same path.
        # shellcheck disable=SC2016  # expanded by bash inside the container
        out="$(run --workdir "$("$(command -v grealpath || echo realpath)" "$rw")" --net sealed -- bash -c 'touch "$1/seen" && echo yes' _ "$rw")"
        check "work dir is reachable by its short /var spelling" "yes" "$out"
        rm -f "$rw/seen"
        export FORK_SANDBOX_SECRET_SHOULD_NOT_LEAK=secret
        # shellcheck disable=SC2016  # expanded by bash inside the container
        out="$(run --workdir "$rw" --net sealed --setenv PASSED='right value' -- bash -c 'printf "%s|%s|%s" "${FORK_SANDBOX_SECRET_SHOULD_NOT_LEAK-unset}" "${IMAGE_BAKED_SECRET-unset}" "$PASSED"')"
        check "environment allowlist includes image ENV" "unset|unset|right value" "$out"
        out="$(run --workdir "$rw" --net sealed -- /opt/image-tool)"
        check "image-only absolute command" image-tool "$out"
        run --workdir "$rw" --net sealed --bind-ro "$ro" -- bash -c 'touch written; cat '"$ro"'/file; ! touch '"$ro"'/blocked' >/dev/null
        if [[ -f "$rw/written" && "$("$(command -v gstat || echo stat)" -c %u:%g "$rw/written")" == "$(id -u):$(id -g)" ]]; then ok "persistent writes are host-owned; read-only bind rejects writes"; else no "persistent writes are host-owned; read-only bind rejects writes"; fi
        run --workdir "$rw" --net sealed -- bash -c 'exit 42' >/dev/null 2>&1; check "exit 42 passes through" 42 "$?"
        run --workdir "$rw" --net sealed -- bash -c 'kill -9 $$' >/dev/null 2>&1; check "self-SIGKILL reports 137" 137 "$?"
        if run --workdir "$rw" --net sealed -- bash -c 'exec 3<>/dev/tcp/1.1.1.1/443' >/dev/null 2>&1; then no "sealed public egress fails"; else ok "sealed public egress fails"; fi
        if run --workdir "$rw" --net sealed -- bash -c 'exec 3<>/dev/tcp/example.com/443' >/dev/null 2>&1; then no "sealed DNS fails"; else ok "sealed DNS fails"; fi

        default_iface="$(ip -4 route get 1.1.1.1 | awk '{for(i=1;i<=NF;i++) if($i=="dev") {print $(i+1); exit}}')"
        host_addr="$(ip -4 -brief addr show dev "$default_iface" | awk '{split($3,a,"/"); print a[1]; exit}')"
        # shellcheck disable=SC2016  # function is evaluated inside the container
        probe='probe(){ local h=$1 p=${2:-443} e; e=$(timeout 3 bash -c "exec 3<>/dev/tcp/$h/$p" 2>&1); case $e in *"Invalid argument"*|*"Network is unreachable"*) echo unreachable;; *"Connection refused"*) echo reached;; "") echo reached;; *) echo timeout;; esac; }'
        out="$(run --workdir "$rw" --net pinned -- bash -c "$probe; probe 1.1.1.1; probe '$host_addr'")"
        check "pinned public reachable, host address unreachable" $'reached\nunreachable' "$out"

        # Discover the per-run gateway inside; it must be blackholed as a destination.
        out="$(run --workdir "$rw" --net pinned -- bash -c "$probe; gw=\$(ip route | awk '/default/{print \$3}'); probe \"\$gw\"")"
        check "pinned gateway destination unreachable" unreachable "$out"

        tcp_port=$((20000 + RANDOM % 20000)); socat "TCP-LISTEN:$tcp_port,bind=127.0.0.1,reuseaddr,fork" EXEC:/bin/true & pids+=("$!")
        out="$(run --workdir "$rw" --net pinned -- bash -c "$probe; probe 127.0.0.1 '$tcp_port'; gw=\$(ip route|awk '/default/{print \$3}'); probe \"\$gw\" '$tcp_port'")"
        # Connection-refused at container loopback proves the host listener was
        # not reached; the gateway address itself is blackholed.
        check "host loopback listener unreachable by loopback and gateway" $'reached\nunreachable' "$out"

        usock="$sockdir/bridge.sock"; rm -f "$usock"; socat "UNIX-LISTEN:$usock,fork" SYSTEM:'printf bridged' & pids+=("$!"); for _ in {1..50}; do [[ -S "$usock" ]] && break; sleep .02; done
        out="$(run --workdir "$rw" --net sealed --bridge "$usock=23456" -- bash -c 'exec 3<>/dev/tcp/127.0.0.1/23456; cat <&3')"
        check "sealed unix-socket bridge" bridged "$out"
        out="$(run --workdir "$rw" --net pinned --bridge "$usock=23459" -- bash -c 'exec 3<>/dev/tcp/127.0.0.1/23459; cat <&3')"
        check "pinned unix-socket bridge" bridged "$out"

        # What gets mounted is the socket's REAL directory, so the path the
        # generated bootstrap connects to and watches has to be canonical
        # too. When it was left raw, a --bridge path through a symlink named
        # a directory that does not exist inside the container: socat could
        # not connect and the watchdog's first `-S` test was already false,
        # so the run died instantly with a bare 143 and said nothing.
        ln -sfn "$sockdir" "$sockdir/../bridge-link"
        out="$(run --workdir "$rw" --net sealed --bridge "$sockdir/../bridge-link/bridge.sock=23458" -- bash -c 'exec 3<>/dev/tcp/127.0.0.1/23458; cat <&3')"
        check "sealed bridge through a symlinked socket path" bridged "$out"
        rm -f "$sockdir/../bridge-link"

        # A bridge readiness probe is a TCP connect against the relay's own
        # listening port; a socat that has bound and is `fork`-ing does not
        # validate its UNIX-CONNECT target until a client actually arrives.
        # So a unix socket with no listener behind it (previously tested
        # here) cannot exercise the timeout path: the probe still succeeds
        # against socat's own listener, and only a later real connection
        # would see the dead peer. To exercise a listener that genuinely
        # never appears, build an image where socat exists (so the
        # pre-flight `command -v socat` probe, which runs with the image's
        # own default PATH, passes) but is not reachable on this backend's
        # fixed sandbox PATH, so the generated bootstrap's bare `socat`
        # invocation fails with "not found" and no listener ever binds. The
        # bridge socket itself only needs to pass the host-side "-S" check;
        # it never gets a connection attempt, so it need not be live.
        dead_sock="$sockdir/dead.sock"
        python3 - "$dead_sock" <<'PY'
import socket, sys
s = socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); s.close()
PY
        nosocat="fork-sandbox-container-nosocat:$RANDOM-$$"
        if "$runtime" build -t "$nosocat" -f - "$repo_dir" >/dev/null <<'EOF'
FROM alpine:3.22
RUN apk add --no-cache bash socat
# Alpine ships socat as a symlink to socat1, so moving what `command -v`
# reports moves the LINK and strands its target: the result is a dangling
# symlink and an image with no usable socat at all, which the pre-flight
# probe then refuses -- the wrong path for this test. Move the real binary
# and drop the stale link.
RUN mkdir -p /outside-sandbox-path \
 && mv "$(readlink -f "$(command -v socat)")" /outside-sandbox-path/socat \
 && rm -f /usr/bin/socat
ENV PATH="/outside-sandbox-path:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
EOF
        then
            marker="$rw/bridge-must-not-run"
            refuses "unreachable bridge listener fails closed" "did not become ready" \
                "$backend" --image "$nosocat" --workdir "$rw" --net sealed --bridge "$dead_sock=23457" -- touch "$marker"
            if [[ ! -e "$marker" ]]; then ok "unreachable bridge listener did not run command"; else no "unreachable bridge listener did not run command"; fi
            "$runtime" image rm "$nosocat" >/dev/null 2>&1 || true
        else printf '  SKIP  no-PATH-socat image build failed\n'; fi

        noip="fork-sandbox-container-noip:$RANDOM-$$"
        if "$runtime" build -t "$noip" -f - "$repo_dir" >/dev/null <<'EOF'
FROM alpine:3.22
RUN apk add --no-cache bash
EOF
        then
            marker="$rw/must-not-run"; refuses "missing ip fails closed" iproute2 "$backend" --image "$noip" --workdir "$rw" --net pinned -- touch "$marker"
            if [[ ! -e "$marker" ]]; then ok "failed gate did not run command"; else no "failed gate did not run command"; fi
            "$runtime" image rm "$noip" >/dev/null 2>&1 || true
        else printf '  SKIP  no-ip image build failed\n'; fi
        "$runtime" image rm "$image" >/dev/null 2>&1 || true
    fi
fi

printf '\n%d passed, %d failed\n' "$pass" "$fail"
(( fail == 0 ))
