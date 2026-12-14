# The mail API

The mail store and the postmaster's state live on the postmaster's host. A
caller with no shell there -- a CI job kicking off a review thread, an
operator interjecting from a laptop, a dashboard doing a read-only export --
still needs to reach them. `kubectl exec` into the postmaster's pod would
work, but exec carries the pod's ServiceAccount powers, which reach every
Secret in the namespace. The mail API is a small HTTP server instead: it
runs only the existing mail and postmaster verbs, from a fixed allowlist,
and authenticates each request with a bearer token bound to the identities
it may use.

It is plain HTTP. It is meant for in-cluster traffic and
`kubectl port-forward`, not for the open internet. A site that wants TLS
fronts it itself.

The server is `scripts/fork-sandbox-mail-api.py`, run as `fork-sandbox
mail-api serve` or `fork-sandbox mail-api mint`. A teammate with Kubernetes
access to the cluster reaches it with no token of their own: see "Team access". The client is
`scripts/fork-sandbox-mail-remote.py`, which `fork-sandbox mail --remote
<verb> ...` and `fork-sandbox postmaster --remote <verb> ...` run
underneath, so a laptop and a CI job invoke the identical command line.

## Who may post as which name

The postmaster's rule 1 clears a thread's needs-operator flag and resets its
spawn budget when a message arrives whose From is not a fleet agent. The
API's part is to decide which names a caller may put in `--from`; what the
mail then does to a thread is the postmaster's rule.

The operator list is `$FORK_SANDBOX_OPERATORS`: comma-separated `@name`s,
no spaces, no empty elements; unset or empty means `@operator`. The server
and the postmaster read the same variable, so there is one source. Only an
operator token may post as a name on the list. The loader refuses to start
if a client entry's identities include a listed name, `mint` refuses to
mint one, and the allowlist refuses `--from <listed name>` from anything
but an operator token, unconditionally. A send with no `--from` is not the
one-way `@noreply` mail it is locally (docs/agent-mail.md): the server runs
the store with `FORK_SANDBOX_MAIL_REQUIRE_FROM=1`, so the store refuses it.

What a client's mail can do depends on which postmaster reads it:

- **Cluster postmaster** (`deliver --cluster`). Only names on the operator
  list carry rule-1 authority. Mail from any other non-fleet sender, a
  client identity such as `@ci-kickoff` included, is delivered and routed
  like fleet mail, but it leaves a thread's flag and spawn budget alone. A
  client `reply` into a flagged thread returns 200 and the flag stays.
- **Laptop postmaster** (`deliver` without `--cluster`). Rule 1 still gives
  every non-fleet sender authority, client identities included. Do not
  issue client tokens against a laptop store.

Known limit. `reply --hops` lets a client set the hop budget of its own
message, so treat a client token as able to keep waking agents in any
thread it can reply into.

## The tokens file

One entry per line, whitespace-separated, `#` comments and blank lines
ignored:

    <role> <sha256-hex-of-token> <label> <identities|-> <caps|->

    operator 9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08  laptop      -            -
    client   2c26b46b68ffc68ff99b453c1d30413413422d706483bfa0f98a5e886266e7ae ci-kickoff  @ci-kickoff  read,grant

The file holds the SHA-256 hash of each token, never the token itself. The
server hashes the presented bearer token and compares it against every
entry with `hmac.compare_digest`.

- `role` is `operator` or `client`.
- An operator entry's `identities` and `caps` fields must both be `-`. An
  operator token may run any allowlisted verb with any `--from` or thread
  argument.
- A client entry's `identities` field is a comma-separated list of the
  `@name`s it may use as `--from` (matched against mail's address
  pattern), or `-` for none. Its `caps` field is a subset of `read`,
  `grant`, `seen`, `target` and `upstream`, or `-`.

A file named `team-token-sha256` beside the tokens file, holding one SHA-256
hex digest, adds one more entry: an operator labelled `team`, for the shared
team token (see "Team access" below). It exists only in the cluster, where
`install --postmaster` puts it; with no such file nothing changes, and a
tokens-file entry labelled `team` is then refused as a duplicate label.
`check --team-hash <hex>` validates a digest the way `serve` would read the
file.

`serve` reads this file once, at startup; rotating a token means rewriting
the file and restarting the server. It refuses to start (exit 2, one line
naming the offending label, never a hash) when:

- any line is malformed, or has an unknown role or cap, or a malformed
  identity;
- two entries share a hash or a label;
- a client entry's identities include a name on the operator list;
- an operator entry has anything but `-` for identities or caps;
- the table has no entries at all.

## `mint`

    fork-sandbox mail-api mint --role operator|client --label <label>
                           [--as @a[,@b]] [--caps read,grant,seen,target,upstream]

`mint` generates a token with a cryptographically random 32-byte value and
prints it alone on the first line of stdout; the second line is the
tokens-file line to append (with the token's hash, not the token). It
writes no file. It applies the same validation the loader applies, so
`mint --role client --as @operator` (or any other listed name) is refused
before a line is ever produced.

## `check`

    fork-sandbox mail-api check --tokens <file>

`check` runs the loader `serve` runs, under the same
`$FORK_SANDBOX_OPERATORS`, and exits. On a good file it prints `ok: <n>
entries (<k> operator, <m> client)` and exits 0. On a bad one it prints the
one line `serve` would refuse with and exits 2. It never prints a hash or a
token. `install --postmaster` runs it on `K8S_MAIL_API_TOKENS_FILE` before
rendering anything.

## HTTP

    GET  /healthz     no auth; 200, body "ok"
    POST /v1/exec      Authorization: Bearer <token>; JSON body
    POST /v1/context-upload/<thread-id>
                       Authorization: Bearer <token>; raw tar body

Request body, capped at 24 MiB by `Content-Length` (checked before the body
is read; missing length is 411, oversized is 413):

    {"tool": "mail", "argv": ["send", "--from", "@ci-kickoff", "..."],
     "stdin_b64": "<base64, optional>",
     "files": {"patch.diff": "<base64>"}}

Response, always JSON:

    200  {"rc": <int>, "stdout_b64": "...", "stderr_b64": "..."}
    4xx/5xx  {"error": "<one line>"}

`400` is a malformed request (bad JSON, an unknown key, a NUL in argv, a
`--body` that is not `-`, an `--attach` naming a file that was not
uploaded, an unreferenced `files` entry, and so on). `403` is an
authenticated caller that this token may not do. `409` is a request whose
`Idempotency-Key` is still being run by another request (see "Idempotency
keys"). `422` is an `Idempotency-Key` reused with a different request. `504`
is a verb that ran past its timeout and was killed.

`--attach <name>` must name a key of `files`, and it must be a plain
basename: non-empty, no `/`, no leading `.`, not `.` or `..`, no NUL or
newline. The server writes each uploaded file into a fresh temporary
directory, substitutes the real path into argv, and removes the directory
once the call returns. At most 256 files per request, 4 MiB decoded per
file, 4 MiB decoded for `stdin_b64`.

The server logs one line per request to stderr: time, label (or `-` when
unauthenticated), tool, verb, HTTP status and rc, with a trailing `replay`
when the response was a recorded one. It never logs the token, the request
body, a file, an idempotency key, or an argv value.

## Uploading a context bundle

`POST /v1/context-upload/<thread-id>` stores a tar as the thread's context
bundle: it runs `mail context-upload <thread-id> --tar <the body>` (see "A
thread's context bundle" in [docs/agent-mail.md](agent-mail.md)) and
answers exactly as `/v1/exec` does, `200 {"rc", "stdout_b64",
"stderr_b64"}` whatever the verb's exit code. The body is the tar itself,
not JSON, and is not subject to the 24 MiB request cap.

Auth is the same bearer token as `/v1/exec`, and the token needs cap
`grant` (an operator passes). Refusals are the same one-line JSON error,
and these come before the body is read:

| status | when |
|---|---|
| 401 | no or bad token |
| 403 | the token lacks cap `grant` |
| 400 | the path does not end in a thread id, or a bad `Content-Length` |
| 404 | no such thread |
| 411 | no `Content-Length` |
| 413 | `Content-Length` over `FORK_SANDBOX_CONTEXT_UPLOAD_MAX_BYTES` (default and maximum 256 MiB), naming the cap and its key |

After a refusal sent before the body was read, the server reads and
discards whatever the client is still sending for at most 5 s, so the
client gets the reply rather than a connection reset.

An accepted body is streamed to a spool file under
`$FORK_SANDBOX_MAIL_ROOT/.postmaster/context/`, never held in memory; a body
shorter than its `Content-Length` is a 400. The spool is deleted when the
call returns. The verb then applies the total cap
(`FORK_SANDBOX_CONTEXT_TOTAL_MAX_BYTES`, default 4 GiB) and the extract
guard, and refuses a closed thread; it reports each as its own exit code (1) with its own message in
`stderr_b64`. Its time limit is 600 s, not 60 s. Both caps are read from the
server's environment. An `Idempotency-Key` is ignored here: a re-upload
replaces the bundle, so a retry is harmless.

On `/v1/exec`, `context-upload <thread-id> --clear` is in the allowlist
(cap `grant`); `context-upload --tar` is refused there (403, pointing at
the upload endpoint).

## Idempotency keys

The postmaster pod restarts with `Recreate`, so the API is down for the
length of a rollout, and a caller whose request was run but whose reply was
lost cannot tell that from a request that never arrived. A request for a verb
that changes state (`send`, `reply`, `seen`, `grant`, `flag`, `unflag`) may
therefore carry an `Idempotency-Key` header: 16 to 128 characters from
`A-Za-z0-9_-` (anything else is a 400). The server does not mint
Message-IDs from it or accept one from the caller; the store alone makes
those, as ever.

- The first request with a key, from a given token, runs the verb. When the
  verb has *completed* (any 200, whatever its rc), the server records the
  response. A later request with the same key and the same body gets the
  recorded response and the verb does not run again; the log line ends in
  `replay`. The same key with a different body is a 422, and nothing runs.
  Keys are per token: another token's identical key is a different key.
- The record is one file under
  `$FORK_SANDBOX_MAIL_ROOT/.postmaster/api-idempotency/`, on the mail
  volume, so it survives a restart of the server. Its name is a hash of the
  token's label and the key, and it holds a hash of the request body and
  the response: never the key. It is written atomically (a synced temp file
  renamed into place), so a reader sees all of a record or none of it.
- A request that dies before the verb completes (the 60 s kill, a crash of
  the server) leaves no record, and its retry runs the verb. A request that
  is refused (401, 403, 400, 413) never reaches the key.
- Records older than 4 days are ignored, and deleted the next time the
  server writes a record. A retry later than that could therefore run
  again. The CLI client's budget is minutes; a caller that resends an
  unanswered request with one key must stop within 4 days.
- Two requests with one key at once run the verb once: the second waits up
  to 30 s for the first, then answers with its record, or with 409 when the
  first has not finished (the client retries a 409). The lock is in the
  server's memory, which is enough because the mail volume has one writer.
- The header is ignored for the read-only verbs, and a server that predates
  it ignores it too (an unknown header is dropped). A client's retries
  against such a server are at-least-once: a send whose reply was lost can
  be delivered twice. The client does not detect the server's version.

## The verb allowlist

The server checks argv *structure* only: which verb, which flags exist for
it, whether a flag takes a value, and how many positionals. The values
themselves are left to `mail` and `postmaster`, which already validate
them. A flag must match exactly -- no `--flag=value`, no abbreviation, no
combined short flags -- and its value is the very next argv element. A
positional that starts with `-` (other than a lone `-`) is treated as a
flag and refused, since there is no way to tell it from one.

`tool: "mail"`:

| verb | positionals | flags | auth |
|---|---|---|---|
| send | 0 | `--from --to* --cc* --subject --body --attach* --hops --header* --allow-namespace* --reach-probe* --host-alias* --seat-resources* --context-secret --review-target --budget --no-grant --grant-pending` | `--from` in the token's identities; `--allow-namespace`/`--reach-probe`/`--host-alias`/`--seat-resources`/`--context-secret`/`--no-grant`/`--grant-pending` also need cap `grant`; `--review-target` also needs cap `target`; `--budget` needs no cap (it only lowers spend) |
| reply | 0 | `--from --reply-to --body --to* --cc* --subject --attach* --hops --header* --upstream-head --upstream-state` | `--from` in the token's identities; `--upstream-head` and `--upstream-state` also need cap `upstream` |
| show | 1 | | `read` |
| tree | 1 | | `read` |
| list | 0 | `--json --header*` | `read` |
| inbox | 1 | `--all` | `read` |
| export | 1 | `--json` | `read` |
| seen | 1+ | | the first positional in the token's identities, and cap `seen` |
| grant | 1 | `--allow-namespace* --reach-probe* --host-alias* --seat-resources* --context-secret --clear --show --json` | `--show` alone needs `read`; anything else needs `grant` |
| context-upload | 1 | `--clear` | `grant`; the tar itself goes to `POST /v1/context-upload/<thread-id>` |

(`*` marks a repeatable flag.)

`tool: "postmaster"`:

| verb | positionals | flags | auth |
|---|---|---|---|
| status | 0 | `--thread --json` | `read` |
| flag | 1-2 | | operator only |
| unflag | 1 | | operator only |

An operator token passes every auth column, for any identity. A client's
identity check compares the flag's value against its own identities list
exactly, so a client can never pass `--from` a name on the operator list:
the loader already refused to load any client entry that lists one.

`send` and `grant` refuse `--context-ro` (403: "a host path has no meaning
over the API") even for an operator, since it names a path on the
server's own host and the API has no way to honor it -- it is left out of
the table entirely rather than given a value form. `--context-secret` is
allowed: a Secret name means the same thing over the API as on the host. It
is a single-value flag and needs cap `grant`, like the other grant flags.

`send` refuses `--services-env` the same way (403: "a cluster seat runs no
services hook"), even for an operator. The values feed a local seat's
host-side services hook, and the API's seats are cluster seats.

`mail`'s own rule that a namespace grant needs at least one
`--reach-probe` still applies over the API: the server only checks that
the flags are individually allowed, not that they are used together, so
that check happens in `mail grant`/`mail send` as it always has.

On `mail send` and `mail reply`, `--header` refuses any name that is
`X-Version`, `X-Upstream-Head`, `X-Upstream-State`, `X-Thread-Budget` or `X-Grant`, or starts with
`X-Review-Target`, compared case-insensitively (403, one line naming the
reason). Those headers are the review-target and upstream contracts (see
[docs/agent-mail.md](agent-mail.md)): only `mail send --review-target` and
the postmaster may write the review-target ones, only `mail reply
--upstream-head` may write `X-Upstream-Head`, and only `mail reply
--upstream-state` may write `X-Upstream-State`, and only `mail send
--budget` may write `X-Thread-Budget` and only `mail send --no-grant` or
`mail send --grant-pending` (cap `grant`) may write `X-Grant`, so no caller
may set them
through `--header`, including an operator token. `list`'s `--header`
is a read-only filter and is never subject to this restriction.

## `--body` and `--attach` over the API

`--body` must be `-`: the body travels as `stdin_b64`, never as a value in
argv (a `--body /path` sent directly to the API is a 400). The `--remote`
client shim does this rewrite for you: `--body <file>` becomes `--body -`
plus the file's bytes as `stdin_b64`, and `--body -` forwards the client's
own stdin. `--attach <path>` becomes `--attach <basename>` with the bytes
uploaded under `files`; two attachments that would collide on the same
basename are refused locally, before anything is sent.

## The `--remote` client

`fork-sandbox mail --remote <verb> ...` and `fork-sandbox postmaster
--remote <verb> ...` behave like the local verb, but run against the API
server instead of the local store. Configuration comes from the
environment first, then from `k8s.env` in
`${FORK_SANDBOX_CONFIG_DIR:-$HOME/.config/fork-sandbox}` (`KEY=value`
lines, parsed by hand, never sourced as shell):

| environment variable | `k8s.env` key | meaning |
|---|---|---|
| `FORK_SANDBOX_MAIL_API_URL` | `K8S_MAIL_API_URL` | e.g. `http://127.0.0.1:8080` |
| `FORK_SANDBOX_MAIL_API_TOKEN_FILE` | `K8S_MAIL_API_TOKEN_FILE` | path to a file holding the raw token |
| `FORK_SANDBOX_MAIL_API_RETRY_SECONDS` | `K8S_MAIL_API_RETRY_SECONDS` | the retry budget in whole seconds; default `300`, `0` turns retries off |

A missing URL or token file, or an empty token, is a one-line error naming
both the environment variable and the `k8s.env` key, and the shim exits 2. With
neither set, a machine that has run `mail-forward --setup` configures itself
instead (see "Team access"); an explicit setting always takes precedence.
Trailing whitespace in the token file is stripped.

The client's request has no proxy and follows no redirect, so the token
only ever goes to the configured URL. On a 200 response it writes the
decoded stdout and stderr byte-exact and exits with the verb's own rc. On
any other status it prints one line, `fork-sandbox <tool> --remote: HTTP
<code>: <error>`, to stderr and exits 2 -- this covers a `401` (bad token)
and a `403` (not allowed) the same as any other failure. A connection
failure is also a one-line error with exit 2.

**Retries.** A server restart is a window in which calls fail, so the client
retries on its own, for every verb: when it cannot connect, loses the
connection, times out waiting for the reply, or gets `409`, `502`, `503` or
`504`. Any other status is a real answer, a 4xx included, and is returned at
once without a retry. The wait before attempt *n*+1 is random between half
of and all of `min(30 s, 1 s * 2^(n-1))` (exponential, jittered, capped), and
the retries stop when the retry budget, counted from the first attempt, is
spent: 300 s by default, set by the environment variable or `k8s.env` key in
the table above, and `0` means a single attempt, exactly as before retries
existed. A budget that is not a whole number of seconds is a one-line error
and exit 2. Each retry prints one line to stderr (`fork-sandbox mail
--remote: attempt 2 failed (<error>); retrying in 1.7 s`); when the budget
runs out the last error is printed as before, followed by `fork-sandbox mail
--remote: gave up after N attempts`, and the exit code is 2.

The retries cover callers that reach the server through a stable endpoint,
such as the in-cluster Service URL. A `kubectl port-forward` to the Service
stays bound to the pod it picked when it started and does not reconnect to
the pod that replaces it after a rollout, so a client behind one retries
until its budget is spent without getting through. Restart the forward after
a rollout, or keep it under a supervisor that does.

For each invocation of a verb that changes state the client makes one
random `Idempotency-Key` and sends the same key on every attempt of that
invocation (see "Idempotency keys"), so a retry after a lost reply returns
the first result, with the same message id, instead of delivering a second
message. Read-only verbs send no key. Against a server that predates the
key, retries are at-least-once.

`mail --remote context-upload <thread-id> --tar FILE` streams FILE as the
body of `POST /v1/context-upload/<thread-id>` (see "Uploading a context
bundle"), reading it in chunks rather than into memory; a retry sends it
again from the start. A missing FILE is refused locally with the local
verb's message and exit 1. When the server answers before the whole file is
sent (a refusal, say an over-cap `413`), the client stops sending and that
answer is the result. `context-upload --clear` goes through `/v1/exec` like
any other verb.

## Team access

A teammate who already has Kubernetes access to the postmaster's namespace can
read panel threads and post into them with no token to ask for and nothing to
mint. The team is fully trusted, so that Kubernetes access *is* the
authorization.

**Onboarding is one command**, run once per machine:

    fork-sandbox mail-forward --setup --context example-cluster \
        --namespace example-ns --name @alice

It records the kube context, the namespace and your own `@name` in
`mail-team.env` under `${FORK_SANDBOX_CONFIG_DIR:-$HOME/.config/fork-sandbox}`,
after checking that your credentials can read the team token (`--no-verify`
skips that; `--port N` picks the local port, default 18765). The context is
always the one you name: the client never falls back to your kubeconfig's
current context, which on a laptop is often a production cluster, and never
runs `kubectl` without `--context`. From then on:

    fork-sandbox mail --remote tree <thread>
    fork-sandbox mail --remote send --to @reviewer --subject "..." --body note.md
    fork-sandbox postmaster --remote status

**What `--remote` does for you.** With no `FORK_SANDBOX_MAIL_API_URL` or token
file configured (those always win), it starts, or reuses, one background
`kubectl port-forward` to the mail API on a stable loopback port. The forward
outlives the command, so the next call finds it, and a lock keeps concurrent
first calls from starting two; there is never one per call. When the
postmaster pod is replaced the forward dies with it: the next call starts a
fresh one, and a call in flight does the same before each retry. It reads the
team token with your own kube credentials on each call and holds it in memory
only; no file on your machine ever holds it (the state directory,
`${XDG_STATE_HOME:-$HOME/.local/state}/fork-sandbox/mail-forward/`, keeps the
forward's pid and port, a lock and kubectl's log). A 401, after a rotation,
is retried once with a freshly read token. `send` and `reply` with no
`--from` use the `@name` you gave at setup; an explicit `--from` wins.

    fork-sandbox mail-forward --status    # running (exit 0) or not (exit 1)
    fork-sandbox mail-forward --stop      # end the forward; the next call restarts it

**What the team token can do: everything an operator can.** It is an
operator-role token (label `team`), so it passes every check in the allowlist
table: any `--from`, any grant flag, any thread, `postmaster flag` and
`unflag`. Its `--from` identities are not limited either. Everything in
"Who may post as which name" applies to it as to any operator token,
including the hop-budget limit. There is one team token, shared; there are no
per-person tokens and no per-person revocation. Whoever can read the Secret
can use it.

**Clearing a flag.** Only names on the operator list
(`K8S_POSTMASTER_OPERATORS`, default `@operator`) carry the postmaster's rule 1
in the cluster, and the team token may post as any of them. A teammate clears
a NEEDS-OPERATOR flag by replying into the thread as one:

    fork-sandbox mail --remote reply --from @operator --reply-to <message-id> \
        --body note.md

Your own `@name` does not clear it, which is the point of the list.
`fork-sandbox postmaster --remote unflag <thread>` is the explicit form.

**The cluster side** is `install --postmaster` with the mail API enabled
(`K8S_MAIL_API_TOKENS_FILE`; see [cluster-postmaster.md](cluster-postmaster.md)):

- It creates Secret `fork-sandbox-mail-api-team-token` (key `token`) if it is
  absent, and never rotates it on a re-install, so re-running install cannot
  lock the team out. The tokens Secret also gets the token's hash as
  `team-token-sha256`, which `serve` reads (above). The raw token is never in
  the pod.
- It renders Role `fork-sandbox-mail-team`: `get` on the one Service
  `fork-sandbox-mail-api`, `get` and `list` on pods, `create` on
  `pods/portforward`, and `get` on the one Secret, nothing else. RBAC cannot
  narrow pods by name or label (the postmaster pod's name changes with every
  rollout), so the pod and port-forward rules are namespace-wide, the least a
  port-forward to a Service takes. The Role is bound to nobody by default.
  `K8S_MAIL_TEAM_SUBJECTS` in `k8s.env` (`user:<name>` and `group:<name>`,
  comma-separated) adds a RoleBinding to exactly those subjects; leave it unset
  for a team whose members are already cluster admins.
- The server image must be new enough to know the team entry. An older
  `serve` ignores the hash and answers the team token with 401; rebuild the
  postmaster image and set `K8S_POSTMASTER_IMAGE` first.

**Rotating the team token** is its own operation:

    scripts/fork-sandbox-k8s.sh install --postmaster --rotate-team-token

It replaces the Secret with a new token and rolls the postmaster pod (the hash
is part of the pod's config checksum), after which the old token stops
working. Teammates do nothing: every call reads the Secret afresh. Rotate when
someone who could read the Secret leaves, or when the token may have leaked.

If a call fails, `kubectl port-forward` is the usual suspect: a local port held
by something else is reported by name (`--port` at setup picks another), and a
`forbidden` from kubectl means the Role is not bound to you, which is the
cluster admin's to fix.

## Running the server

    fork-sandbox mail-api serve --tokens /path/to/tokens --listen 0.0.0.0:8080

`serve` runs `mail` and `postmaster` by absolute path, next to its own
script, with the environment it was started under -- so `FORK_SANDBOX_MAIL_ROOT`
reaches it the same way it reaches a local invocation. It never opens a
shell.

## Out of scope here

This server does not reload tokens without a restart, does not rate limit,
and does not terminate TLS. Deploying it in a cluster is covered in
[docs/cluster-postmaster.md](cluster-postmaster.md).
