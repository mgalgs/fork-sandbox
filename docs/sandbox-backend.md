# The sandbox backend interface

Everything in this repository above the sandbox is ordinary bash: clone a repo,
provision it, run an agent in it, fetch a branch back, write down what happened.
Only one layer is Linux-specific — the part that actually isolates the agent —
and this document defines the contract that layer implements, so another
implementation can be dropped in without the layers above knowing.

**Status: `sandbox-backend-bwrap` and `sandbox-backend-container` implement
this contract, and `claude-sandboxed` and `agent-sandboxed` are their two
callers.** The contract was written
down before the extraction because it is the part that has to be right; a
backend that gets it wrong is not a weaker sandbox, it is a sandbox that lies.

## Why an interface at all

Three reasons, in the order they will bite:

1. **macOS.** bubblewrap, pasta and network namespaces have no macOS
   equivalent, and `sandbox-exec` cannot express pinned egress or a sealed
   bridge. A Linux container is the honest port, and it is a *different
   backend*, not a patch to this one.
2. **Kubernetes.** A cloud fleet of agents wants the same run shape — clone,
   work, return a branch, die. Writing this down is what made it possible to
   see that a cluster is *not* another backend: the pod is already the sandbox,
   and the options below that name host paths do not survive the trip to
   another node. See [kubernetes-runs.md](kubernetes-runs.md).
3. **Honesty.** Writing the guarantees down as a contract makes it possible to
   say which of them a given backend actually holds. Before this existed it was
   implicit in 1,000 lines of flag handling inside `claude-sandboxed`.

## The command line

```
sandbox-backend-<name> [options] -- COMMAND [ARG...]
```

| Option | Meaning |
|---|---|
| `--workdir DIR` | The one writable project directory. Becomes the command's cwd. Required. |
| `--bind-ro PATH` | Mount PATH read-only at the same path inside. Repeatable. |
| `--bind-rw PATH` | Mount PATH read-write at the same path inside. Repeatable. |
| `--bind-ro-at SRC DEST` | Mount SRC read-only at a *different* path inside. Repeatable. |
| `--bind-rw-at SRC DEST` | Mount SRC read-write at a *different* path inside. Repeatable. Carries `--bind-rw`'s risk, so SRC is refused on the same list as `--workdir`. A client that synthesizes state on the host cannot work without it: `claude-sandboxed` builds a throwaway `~/.claude` in its own state dir and has to mount it at `$HOME/.claude`. |
| `--net pinned\|sealed` | The network mode. Required — there is no default, because the default would be the one nobody chose. |
| `--bridge SOCKET=PORT` | Make host unix socket SOCKET reachable at `127.0.0.1:PORT` inside. Repeatable. PORT must be ≥1024. Sealed mode always; pinned mode only on a backend that declares `pinned_bridge=1` (see [Bridges in pinned mode](#bridges-in-pinned-mode)). |
| `--hosts-alias NAME` | Map a validated DNS hostname to `127.0.0.1` inside. Repeatable. This lets a bridged Host-routed endpoint retain the hostname its ingress expects while connecting only to the loopback relay. |
| `--setenv K=V` | Set one variable inside. Repeatable. The environment is otherwise empty. |
| `--prepend-path DIR` | Prepend DIR to the sandbox `PATH`. Repeatable. |
| `--hostname NAME` | Set the sandbox hostname, so a prompt can show where it is. |
| `--run-dir DIR` | A directory the caller already manages for the life of this run. When given, this invocation's scratch root (see guarantee 1 below) is created under it; when absent, it falls back to a fresh directory under the fork machinery's own scratch root. Optional, and gated behind the `run_dir` capability below — a caller passes it only to a backend that advertises `run_dir=1`. |
| `--` | Ends option parsing. Everything after is the command, passed verbatim. |

Backends may add their own options — a container backend needs an image, and
a hypothetical VM backend would need a disk and a machine type. Those are
declared by the backend and must not be required for the contract above to
work.

### Bridges in pinned mode

In sealed mode a bridge is the only way to reach anything. In pinned mode a
route out already exists, so a bridge there is not about reachability: it
carries a service whose host half holds something the sandbox must not. The
case it exists for is a per-run credential proxy: the sandbox holds a
placeholder key and talks to the bridge, and the host half adds the real key on
the way out (the agy harness does this; see [agy.md](agy.md)). Nothing about
pinned egress changes: the relay's port is the sandbox's own loopback, and the
host's loopback stays unreachable. Sealed bridges behave exactly as before.

### Mount order

A backend applies mounts in sequence, and a mount over a directory hides every
mount already made inside it. So the order is part of the contract, not an
implementation detail: **binds are applied shallowest destination first**, and
one that lands inside another's destination therefore survives it. Binds at
equal depth keep the order above — read-only, read-write, then the remapped
forms — which is what lets `--bind-ro-at` re-protect a path inside the writable
work dir.

Callers depend on this. `claude-sandboxed` binds the self-review skills at
`$HOME/.claude/skills/<name>` and also remaps the whole of `$HOME/.claude` to a
per-run state dir; only depth ordering gives it both. A backend that applies
binds in the order the flags arrived instead will drop the nested ones without
saying anything — the sandbox comes up, the command runs, and the files are
simply not there.

The order the caller passes the flags in does not matter, and must not.
`sandbox-backend-container` gets this from Docker, which sorts its own mounts
by destination depth; `sandbox-backend-bwrap` sorts them itself, because bwrap
does not. `tests/sandbox-backend-bind-order-test.sh` holds both to it.

One consequence for a backend that creates a missing destination: create it as
the invoking user, or a caller that owns the tree it lands in will not be able
to remove it afterwards.

## Asking a backend about itself

```
sandbox-backend-<name> --capabilities
```

Prints `key=value` lines to stdout and exits 0, running nothing. Keys
defined:

| Key | Values | Meaning |
|---|---|---|
| `toolchain` | `host` \| `image` | Whether the sandbox inherits the host's userland. |
| `hosts_alias` | `1` | Whether the backend supports `--hosts-alias`. Callers needing an endpoint hostname must refuse when it is absent. |
| `run_dir` | `1` | Whether the backend supports `--run-dir`. Absent means the backend predates the option and would reject it like any other unknown flag, so a caller passes `--run-dir` only when this is `1` and otherwise leaves the backend to its own scratch location — costless, since `--run-dir` only chooses where scratch lives and has no effect on isolation. |
| `pinned_bridge` | `1` | Whether `--bridge` also works with `--net pinned`. Absent means sealed-only bridges, as before; a caller that needs a pinned bridge refuses to start rather than pass one. |
| `chromium_own_sandbox` | `0` \| `1` | Whether chromium's own inner sandbox (nested user namespaces) works under this backend, so a caller never has to discover it by trying `--no-sandbox`. Absent defaults by toolchain: `1` for `host`, `0` for `image`. See [visual-browser.md](visual-browser.md). |

`host` means the backend mounts the host's `/usr`, so a binary bound in from
the host runs — bwrap. `image` means the userland comes from somewhere else and
a host binary has neither its interpreter nor its shared libraries — the
container backend, whose `/usr` is its image's.

The callers need this to decide whether to bind the agent CLI, node, and a
virtualenv's interpreter from the host, or to expect the sandbox to carry them.
It is asked of the backend rather than derived from `uname` because it is a
fact about the *sandbox*, not about the machine: a Linux host running the
container backend has the same problem a Mac does, and deriving it from the
host would leave that case broken and untestable.

A backend that does not implement this option exits nonzero, and callers read
that as `toolchain=host` — the status quo, so a backend written against the
earlier contract keeps working unchanged. Unknown keys are ignored, so a newer
backend may declare more than a given caller understands.

## The guarantees

A backend that cannot hold all six is not a backend; it is a different tool that
should say so in its own name.

1. **Filesystem.** The only writable paths are `--workdir`, each `--bind-rw`
   and `--bind-rw-at`, and ephemeral scratch (`/tmp` and `$HOME`) that does
   not survive the run. Scratch is disk-backed, not memory-backed: each
   invocation gets its own fresh, mode-0700 directory (see `--run-dir`
   above), removed when the sandbox exits. Everything else is read-only or
   absent. Nothing the command writes reaches the host except through those
   paths.
2. **The home directory is not inherited.** `$HOME` inside is a fresh, empty,
   ephemeral directory. Host dotfiles — `~/.ssh`, cloud credentials, shell
   history, agent config — are absent unless a `--bind-*` names them
   explicitly. This is the one that matters most in practice.
3. **Pinned egress** reaches the public internet through the host's default
   route only. It does **not** reach host loopback, VPN or tunnel interfaces, or
   any address that only exists on them. It *does* reach the host's LAN — see
   the limits below.
4. **Sealed egress** reaches nothing. No internet, no LAN, no DNS. The only
   crossings are the `--bridge` sockets, and each carries exactly one TCP
   endpoint the caller named.
5. **The environment starts empty.** Only what `--setenv` and `--prepend-path`
   put there, plus the minimum a shell needs to function. Host variables — and
   therefore host secrets in variables — do not leak in.
6. **The exit code is the command's.** Not the backend's, not a wrapper's. The
   layers above use it to decide whether a run failed, so a backend that
   substitutes its own breaks failure detection silently.

## The limits every backend must state

A guarantee list invites the reader to assume everything else is covered. It is
not. A backend documents, in its own header:

- **Isolation strength.** Shared-kernel namespaces (bwrap, plain containers)
  mean a kernel bug is an escape. A syscall-virtualizing runtime (gVisor) or a
  microVM (Kata, Firecracker) is stronger and should say so.
- **Syscall filtering.** Whether a seccomp profile is applied. The bwrap backend
  applies none.
- **LAN reachability in pinned mode.** With bwrap+pasta the sandbox's traffic is
  re-originated from the host's own address, so LAN services that authenticate
  by network position cannot tell the sandbox from the host. A backend on a
  different network model must say what its equivalent is.
- **Resource limits.** Whether CPU, memory and disk are bounded. The bwrap
  backend bounds none of them. Scratch (`/tmp` and `$HOME`) is disk, not
  memory, in both backends, so it no longer competes with host RAM the way a
  tmpfs did, but neither backend caps its size, so a runaway sandbox can
  still fill the disk it lives on. In bwrap, the sandbox's root (`/`) is a
  separate thing from scratch: it is bwrap's own newroot, an ordinary
  uncapped tmpfs that this backend never remounts or caps, so anything a
  workload writes outside `$HOME`, `/tmp`, the work dir and the binds still
  lands in host RAM.
- **What a SIGKILL leaves behind.** Teardown that runs from a trap does not run
  when the trap is skipped, which includes this invocation's scratch root —
  potentially much larger than the small per-run state dir each backend also
  leaves. Both backends sweep for orphaned scratch roots on every new
  invocation, as a backstop: each root's own lock file says whether its
  owning process is still alive (a still-running sandbox is never touched,
  regardless of age), and only a root from before this lock existed falls
  back to an age check.

## Backends

### `bwrap` — Linux, today

`sandbox-backend-bwrap`. bubblewrap for filesystem and process isolation, pasta
for pinned egress, a socat pair per bridge (sealed or pinned) — the backend runs the
sandbox half of each bridge, the caller runs the host half and owns tearing it
down. Strength: shared-kernel namespaces, no seccomp. Its own header states the
limits above in full.

It declares one backend-specific option, which this contract allows and
deliberately does not adopt: `--net unpinned`, full egress including tunnels.
The contract offers `pinned` and `sealed` only, because a mode whose guarantee
is "none" does not belong in a guarantee list. It exists for the one case the
pin breaks — a VM on a libvirt or docker bridge, which has to be addressed by
its bridge address — and it prints a warning naming what it gave up.

### `container` — the macOS answer

`sandbox-backend-container` runs the command in a Linux container. Mounts
implement the filesystem allowlist, a network-less container implements sealed
egress, and destination blackhole routes implement pinned egress. On macOS the
container's Linux VM provides the kernel, so the port stops being a port and
becomes a second backend. It declares one backend-specific option, `--image`.
Its mechanism, threat model, and limits are described in
[sandbox-backend-container.md](sandbox-backend-container.md).

It also declares bwrap's `--net unpinned`, on the same terms and for the same
reason: a plain per-run bridge, reaching tunnels, VPNs and other bridge
networks, with a warning naming what it gave up. Listing it here rather than
only in its own doc keeps this table an honest answer to "which backends can
be asked for unrestricted egress" — the question a reader comes to the
contract to settle.

### Kubernetes — deliberately not a backend

There is no `k8s` backend planned, and that is a decision rather than a gap.

Two options in the table above are *local*. `--bind-ro` and `--bind-rw` assume
the thing running the command can see the path, which is free on one machine and
false for a pod on another node — and the callers lean on it hard, for the clone
itself, the object store a `--shared` clone reads its history through, and
caches measured in gigabytes. The work also returns by `git fetch` from a
bind-mounted clone, which needs a shared filesystem.

More to the point, in a cluster **the pod already is the sandbox**: its spec
supplies the namespaces, the filesystem policy and the egress control this
contract describes. A backend inside a Job would isolate twice and inherit
host-path assumptions in exchange for nothing.

So the cluster path moves the whole *run* rather than one command, which is a
different verb at a different layer. It is designed in
[kubernetes-runs.md](kubernetes-runs.md), and this contract stays honestly
local.

## Selecting one

`FORK_SANDBOX_BACKEND` names the backend; the default is `bwrap`. The layers
above resolve `sandbox-backend-$FORK_SANDBOX_BACKEND` on `PATH` first — which is
how a backend that does not live in this repository gets used — and then beside
the calling script, so a checkout works before `install.sh` has run.

`FORK_SANDBOX_BROWSER` overrides the in-sandbox browser detection that feeds
the generated prompt's `## Browser` section (see
[visual-browser.md](visual-browser.md)): `0` or `none` forces the "no browser"
announcement regardless of what is actually installed; unset or `auto` (the
default) detects normally.
