# Agent mail

A fleet of agents that work asynchronously and talk to each other by
email.

Everything else in this repo runs *one* agent: you write a handoff,
`fork-sandbox run` puts a session in a sandbox, and a branch comes back.
Agent mail is the layer above that. Agents here are email-equipped
virtual workers with standing instructions and a mailbox. You mail one of
them; it wakes up in a sandbox, reads the thread, does something, and
replies. Its reply is mail too, so it can wake somebody else. The
conversation is the program.

Three scripts and a renderer, each doing one job and knowing nothing
about the next:

| Script | Job | Knows about |
|---|---|---|
| `fork-sandbox mail` | the store: write and read messages | files under the mail root |
| `fork-sandbox fleet` | the registry: who the agents are | personas and `fleet.yaml` |
| `fork-sandbox postmaster` | the router: wake agents, harvest replies | all of the above, plus `fork-sandbox run` |
| `fork-sandbox-mail-render.py` | the view: a thread as HTML or as text | the store's file format |

The store has never heard of an agent. The registry has never heard of a
message. Only the postmaster knows both, and it is the only piece that
spawns anything.

## The mental model

**An agent is a (persona, mailbox) pair.** The persona is a markdown file
of standing instructions; the mailbox is an `@name` address. Nothing else
constitutes an agent — there is no process, no daemon, nothing running
between wakes.

**Addressing is the whole mechanism.** `To:` wakes an agent, and so does
`Cc:` by default — a Cc'd agent is told plainly that no response is
requested, but is free to reply when something genuinely matters, same
as a colleague reading a real Cc line. A seat that should stay silent no
matter what sets `wake-on-cc: false`; that asymmetry is what makes a
"maintainer who mostly watches" seat free, not the mere fact of being
Cc'd. A fleet with a top-level `triage:` block goes one step further: a
small classifier reads just the triggering message and decides whether
each Cc'd observer's wake is worth the spend at all (see "The Cc triage
gate" below). `To:` is never gated this way — only an observer-tier Cc
wake is a candidate for staying silent by default.

**The thread is the memory.** A wake carries its triggering message; the
full thread is readable on demand from a read-only mount. The old
whole-thread prompt compensated for wakes having no store access. Session
resume still saves money, but is only an optimization: the mounted thread
remains available when a session is lost or cannot resume.

**Privacy is addressing, not access control.** There are no ACLs. A
private conversation is just a thread whose recipients are its
participants. An agent's world is the thread it was woken for — the
sandbox has no mail tooling and no write access, but can read the one
thread it was woken for through the mount. On the host, the store is a
directory of plain files and you can read all of it.

**Real email is the model.** Whenever a design question has an email
answer, this takes the email answer: RFC 5322-shaped headers, reply-all
by default, `Re:` subjects, `> ` quoting that nests to `> > `, mailing
lists that stay unexpanded in the archive.

## The store

`fork-sandbox mail` is a shared maildir-style message store. It writes
and reads; it never routes, never spawns, and has no idea whether an
address belongs to anything real.

```bash
fork-sandbox mail send --from @operator --to @reviewer,@scribe \
    --subject "patch 3 of the series" --body ./note.md
fork-sandbox mail reply --from @reviewer --reply-to <message-id> --body -
fork-sandbox mail show  <message-id>
fork-sandbox mail tree  <thread-id>
fork-sandbox mail list [--json] [--header 'Name: value']...
fork-sandbox mail inbox reviewer [--all]
fork-sandbox mail seen  reviewer <message-id>...
```

`--to` and `--cc` each take a comma-separated list and may be repeated;
repeats accumulate, so `--to @reviewer --to @scribe` is the same message
as `--to @reviewer,@scribe`.

### Listing and filtering threads

Bare `list` prints one tab-separated line per thread: thread id, message
count, the root's `Subject`, the last message's `Date`. Any flag switches
to the filterable form, which sorts by thread id:

- `--json` prints one JSON array (`[]` when nothing matches), one object
  per thread.
- `--header 'Name: value'` (repeatable) keeps only threads whose **root**
  message -- the first `.msg` in the thread -- has that header. It uses
  the same spelling as `send --header` (split on the first `:`, both sides
  stripped), but any header name is allowed, core or `X-`. The name matches
  case-insensitively, the value exactly; several `--header`s are ANDed; a
  header repeated on the root matches if any occurrence's value equals.
  Replies never count, and a thread whose root cannot be parsed never
  matches. It works with or without `--json`.
- Any other flag or a positional is an error (exit 1).

Each JSON object:

| key | meaning |
|---|---|
| `thread` | the thread id |
| `messages` | number of `.msg` files |
| `subject`, `from`, `date` | the root's `Subject`, `From`, `Date` |
| `last_date` | `Date` of the last message |
| `root_headers` | every header line of the root, in file order, as `[name, value]` pairs (the same shape as `export --json`'s `headers`) |
| `review_target` | the thread's **current** target `{"branch", "sha", "version"}` from its state file, which the postmaster moves as the author re-rolls; `null` when there is none |

A root's `X-Review-Target-Set` header (visible in `root_headers`) is the
*original* target; `review_target` is where it stands now. A thread whose
root cannot be parsed appears, unfiltered only, as
`{"thread", "messages", "error"}`.

Example: find the open review thread for a PR, stamped at kickoff with
`--header 'X-Demo-PR: 42'`:

```bash
fork-sandbox mail --remote list --json --header 'X-Demo-PR: 42'
```

### Layout

Under `$FORK_SANDBOX_MAIL_ROOT` (default
`/var/tmp/claude-scratch/agent-mail`):

```
<root>/threads/<thread-id>/<NNN>-<uuid>.msg     NNN = 3-digit arrival seq
<root>/threads/<thread-id>/attachments/<basename>
<root>/agents/<name>/seen                       append-only message-id list
<root>/.postmaster/                             router state (see below)
<root>/.postmaster/review-target/<thread-id>.env  a thread's shared review
                                                   target (see "The review
                                                   target" below)
<root>/.postmaster/upstream-head/<thread-id>.env  the last upstream-moved
                                                   announcement (see "Upstream
                                                   moved" below)
<root>/.postmaster/upstream-state/<thread-id>.env  open or closed (see
                                                   "Upstream closed" below)
<root>/.postmaster/services-env/<thread-id>.env  KEY=VALUE lines for the
                                                   seats' services hook (see
                                                   "A thread's services-hook
                                                   environment" below)
<root>/.postmaster/context/<thread-id>/          the thread's context bundle
                                                   (see "A thread's context
                                                   bundle" below)
```

A thread id is the Message-ID of the message that started it, so a thread
root's `Message-ID` and `Thread-ID` are equal. `NNN` counts arrival order
within the thread and starts at `001`.

### Message format

RFC 5322-shaped: a header block, a blank line, the body verbatim.

```
Message-ID: <uuid>              generated by the store, never caller-supplied
Thread-ID: <root uuid>
Date: <RFC 2822, UTC>
From: @<name>
To: @<name>[, @<name>...]
Cc: @<name>[, @<name>...]       omitted entirely when empty
Subject: <text>
In-Reply-To: <parent uuid>      replies only
References: <uuid> <uuid>...    replies only, root-to-parent order
X-Hops: <int>                   default 8 on a new thread
X-Thread-Budget: <int>          root only, `send --budget` only
X-Grant: none|pending           root only, `send --no-grant` or
                                 `send --grant-pending` only
X-<Name>: <value>               any number of caller-supplied custom
                                 headers, one per repeatable --header
                                 'X-Name: value' flag on send/reply
X-Attachment: attachments/<basename>    one line per attachment
```

Ids are bare uuids: no angle brackets, no `@domain`. `Message-ID` and
`Thread-ID` are literal uuid values.

A `reply` with no `--to` is reply-all: the parent's `From` + `To` + `Cc`,
deduped, minus the sender. Its subject defaults to `Re: ` + the parent's.
Its `X-Hops` is **copied verbatim** from the parent — decrementing is the
router's job, not the store's, and `--hops` is the override the router
(or an operator) uses to do it.

`--header 'X-Name: value'` on `send`/`reply` may be repeated and sets an
arbitrary custom header; the name must match `^X-[A-Za-z0-9-]+$` and may
not be `X-Hops`, `X-Attachment`, `X-Upstream-Head` or `X-Upstream-State`
(any letter case), which the store writes itself (the last two only through
`reply --upstream-head` and `reply --upstream-state`). The
postmaster uses this to stamp `X-AI-Persona`/`X-AI-Harness`/`X-AI-Model`/
`X-AI-Network` attribution on every harvested reply (see "The event
stream" in the postmaster section); the `--text` render view shows it as
a bracketed suffix on `From`.

### The header contract

A foreign reader of the store — code in another repo, walking the thread
tree directly — has no sample to infer header semantics from. This
section is what to map against. The rule comes first because it is what
makes the rest of this section trustworthy over time: **additions are
allowed; silent semantic changes to an existing header are not.** The
store accepts arbitrary `X-*` headers on any message (except the ones it
owns itself), so the mere *presence* of a header carries no authority by
itself — authority is per-header, and this is where each header's
authority is written down.

- **RFC 5322 core** — `Message-ID`, `Thread-ID`, `Date`, `From`, `To`,
  `Subject`: store-written, always present on every message. `Cc` is
  store-written but present only when non-empty, omitted entirely
  otherwise. `In-Reply-To` and `References` are store-written but
  present only on replies — a thread root has no parent to reference, so
  both are absent on it (see "Message format" above).
- **`X-Hops`**: store-written. Default 8 on a new thread; copied
  **verbatim** from the parent on reply — decrementing is the
  postmaster's job, not the store's (see above). Always present.
- **`X-Thread-Budget`**: root only; store-written by `mail send --budget
  <n>` (a positive integer, no leading zero; anything else is refused
  before the thread exists). It is this thread's own cap on seat spawns:
  the postmaster's budget for the thread is the lower of it and
  `$FORK_SANDBOX_THREAD_BUDGET` (routing rule 3). ABSENT — or malformed,
  which the store never writes but a hand-edited root could carry — means
  the global budget, exactly as before the header existed. `--header`
  refuses it in any letter case, `reply --budget` is refused, `ingest` and
  `--emit` refuse it, and the mail API refuses it as a raw header for
  every token, an operator's included (`send --budget` is the only way to
  set it, and needs no cap: it can only lower spend).
- **`X-Grant`**: root only; store-written by `mail send --no-grant` (the
  literal `none`; refused together with `--allow-namespace`,
  `--reach-probe`, `--host-alias`, `--seat-resources`, `--context-ro` and
  `--context-secret`). It says the
  thread was opened with **no environment**: a `backend: k8s`,
  `grant: required` seat on it spawns at once with no grant flags instead
  of holding, and `mail grant <tid> <values>` refuses it. ABSENT means "a
  grant may be required" — today's hold — and must never be read as "no
  environment". The literal `pending`, written by `mail send
  --grant-pending` (refused together with `--no-grant` and with every
  grant flag above), says the grant **is coming later** (`mail grant
  <tid>` once the environment is up): such a seat holds exactly as for an
  absent header, but quietly — no `no-grant` flag — until the grant
  arrives or the postmaster's grant-pending timeout runs out (see
  "Cluster seats"). Any other value reads as absent. `--header` refuses it
  in any letter case, `reply --no-grant` and `reply --grant-pending` are
  refused, `ingest` and `--emit` refuse it, and the mail API refuses it as
  a raw header for every token, an operator's included. `send --no-grant`
  and `send --grant-pending` over the API need cap `grant`: choosing a
  thread's environment is grant authority.
- **`X-Attachment`**: store-owned; `--header` refuses to set it directly.
- **`X-AI-Persona`**: postmaster-stamped on every harvested reply. ABSENT
  means the message was not a harvested reply — an operator message or
  external mail. Absence here is attribution information, not an error;
  this is the one X-AI-* header whose absence means "not harvested".
- **`X-AI-Harness` / `X-AI-Model` / `X-AI-Network`**: postmaster-stamped on
  a harvested reply too, but only when the seat's value is known
  (non-empty). ABSENT means UNKNOWN, not "not harvested": a handler seat
  has no harness, model or network at all, and an LLM seat with no
  configured model omits `X-AI-Model` while still carrying `X-AI-Persona`.
  Never read the absence of these three as a message-type discriminator.
- **`X-Depth`**: an ecosystem header, stamped by lkml-review tooling —
  never by this store or its postmaster. ABSENT means UNKNOWN, not zero
  and not any other number. A reader must never default an absent
  numeric header to a value that can satisfy a threshold: the defect that
  motivated writing this contract down mapped a missing `X-Depth` to
  `-1`, which happened to satisfy a `depth <= 1` posting rule, and the
  tooling emitted confident, wrong convergence numbers on the strength of
  a header that was never there.
- **`X-Seats`**: the value preserves first-seen expansion order, and that
  order carries no meaning. The example line below is expansion order
  (from `--seats @panel,@ci` where `panel` expands to `core,docs,tests`)
  — deliberately not alphabetical, so a real header diffs clean against
  this doc.

  ```
  X-Seats: @core, @docs, @tests, @ci
  ```

  - Cover/thread-root only. A reply carrying X-Seats is noise; ignore it.
  - A v2/v3 cover is a reply posted by the author seat and carries no
    X-Seats authority.
  - Value is the store's canonical address-list format: @-prefixed,
    ", "-joined, as mail_validate_addr_list normalizes To:/Cc:.
  - Fully-expanded seats only. A list address in the value is a contract
    violation; a reader must never expand.
  - ABSENT: the seated panel is unverifiable. A reader must not emit a
    positive/converged verdict. Blocking verdicts are unaffected — those
    are claims someone actually made. No fallback to To:/Cc: derivation.
  - Trust: a verdict is exactly as trustworthy as the thread root's
    author. Anchored, not self-certifying.
- **`X-Review-Target-Set`**: stamped only on the message that set or
  moved a thread's shared review target — `mail send --review-target`
  opening the thread, or the `sets` seat's harvested reply carrying
  `Version:`. It is the sole setter signal; a message without it never
  moved the target, whatever else it says. See "The review target" below.
- **`X-Review-Target`**: stamped on every harvested reply from a `follow`
  seat, and also present on the setter message itself. On a `follow`
  reply, it is the target that wake was **spawned** at, recorded at spawn
  time and never re-read at harvest — the target can move while that
  reviewer is still working from the old one, and the header must say
  what the reply is actually about, not what is current now.
- **`X-Upstream-Head`**: `<branch> <sha>` (space-separated, a full
  40-hex sha), stamped only by `mail reply --upstream-head
  <branch>:<sha>`: the human-owned upstream branch moved to that commit.
  Never settable through `--header` (refused by the store and, for every
  token, by the mail API). Only a message from a sender that is not a
  fleet agent is acted on; a fleet agent's copy is ignored. See "Upstream
  moved" below.
- **`X-Upstream-State`**: `closed` or `open`, stamped only by `mail reply
  --upstream-state closed|open`: the upstream pull request was closed or
  merged, or reopened. Never settable through `--header` (refused by the
  store and, for every token, by the mail API). Only a message from a sender
  that is not a fleet agent is acted on; a fleet agent's copy is delivered
  and ignored. See "Upstream closed" below.
- **`X-Version`**: the version of the review target a message belongs to.
  On the setter message, the new version. On a `follow` reply, the
  spawned target's version. On any other harvested reply from the `sets`
  seat while a target exists, the current version. Absent when the
  thread has no review target.

### Addresses

Every address matches `^@[a-z0-9][a-z0-9-]*$` — lowercase alphanumeric
and hyphens, no leading hyphen. Anything else is refused. The store does
not consult the registry: an address here is a string, not a claim that
anyone will answer.

### One-way mail: `@noreply`

A sender that holds no mailbox (an operator-side session relaying a
message, say) can leave out `--from`: `send` then stamps `From: @noreply`,
and an explicit `--from @noreply` means the same. Inventing a sender name
instead would point replies at a mailbox nobody reads. `@noreply` is the
only marker; there is no other header for it, and From stays a required
header everywhere else (`ingest`, the mail API, rendering, the postmaster,
which treats it like any external sender).

- It is never a recipient: `send` or `reply` naming `@noreply` (bare or
  `@noreply:<host>`) in `--to` or `--cc` is refused.
- `reply` drops it, in either form, from the reply-all set. When nothing
  else is left the reply is refused as a one-way message with no return
  address and nothing is written; `--to` still works. `reply` itself
  still needs `--from`.
- `lane-mail.sh register noreply` is refused, so no real mailbox ever
  answers to it.
- Across hosts it qualifies like any other address: `--emit` prints
  `@noreply:<this host>` and the receiving `ingest --peer` keeps that form,
  so lane-mail.sh's "`--from` must be a lane on this host" check passes.
- The mail API keeps `--from` required: it runs the store with
  `FORK_SANDBOX_MAIL_REQUIRE_FROM=1`, under which a send without `--from`
  is refused as before, so a remote client cannot post anonymously.

### Attachments, and the things that are refused

Attachments are copied into the thread's `attachments/` directory, capped
at 4 MiB each. The directory is flat and keyed on basename alone, so:

- a basename already staged with **different** content is refused —
  overwriting it would leave an earlier message's `X-Attachment` pointing
  at the wrong bytes;
- identical content under the same basename is accepted silently (two
  messages may legitimately share one file);
- two `--attach` arguments in one command that collide on basename and
  differ in content are refused for the same reason;
- a basename containing a newline is refused, because the staged list is
  `/`-joined and split with `read -ra`, which would silently truncate it.

Header values containing raw newlines are refused everywhere, including a
caller-supplied `--subject`. Everything up to the first blank line parses
as headers, so a newline in a value forges or truncates header lines.

### Concurrent posts

Two messages landing in one thread at once race for the same `NNN`. The
store resolves this with an `mkdir` lock rather than check-then-write: a
poster reserves `<NNN>.seq`, a directory name carrying no uuid, so two
posters guessing the same number contend for the *identical* path and
`mkdir` fails atomically for the loser. The loser bumps and retries. A
failure that is not "slot taken" — permission denied, ENOSPC, a read-only
thread directory — aborts with a diagnostic instead of spinning, since
retrying fixes none of those.

Reservation directories are never removed. Removing one would free the
number for reuse while a message still occupies it, which is the
duplicate-`NNN` bug the scheme exists to prevent.

### What `inbox` is for

`inbox <name>` is the one privacy-shaped verb: it surfaces only messages
naming `@<name>` in `To` or `Cc`, unseen by default, all of them with
`--all`. `show`, `tree`, `list` and a plain `grep` of the store see
everything — they are host-side operator tools. An agent that only calls
`inbox` for its own name sees only its own mail; anything with
filesystem access to the store sees all of it.

## Lane mail

`lane-mail.sh` is this store at a separate root, for mail between
interactive sessions working in lanes (`@frontend`, `@docs`). A mailbox
belongs to the lane, not the session, so mail survives a handoff to the
next session. Its header has the details and why the root is separate.

A session takes a lane with `lane-mail.sh register <lane>`. That lets the
unread-mail hooks show the inbox between turns, but it does not wake an
idle session. To be woken, run the watcher's `--wait` mode as a
background command, not a Monitor, which expires on a timer:

```
lane-mail-watch.sh <lane> --wait     # run_in_background; exits when mail lands
```

Handle the mail, mark it `lane-mail.sh seen <lane> <id>...`, then launch
`--wait` again. Relaunching before marking fires again at once on the same
messages. A watcher launched by a session registered to that lane exits 3
once the session runs `lane-mail.sh unregister` (at handoff): do not
relaunch it, the lane's mail is the successor's now. Mail that lands in
the moment before it notices is still printed (exit 0), followed by a line
saying the session no longer holds the lane: leave that mail to the
successor and do not relaunch either. Only a session registered to a lane
launches `--wait` for it; a watcher launched by any other session never
exits on its own, so a retired session relaunching one would be woken for
its successor's mail for good.

`lane-mail.sh lanes` lists the lanes there are: registered (`live` while a
registering session's Claude Code process still runs, `stale` once none
does), mailbox-only, remote ones that have written here, and peer hosts, as
`<source><TAB><lane><TAB><description><TAB><last seen>` lines. Last seen is
when the lane-mail hook last ran for one of the lane's sessions (it runs
every turn), empty for unregistered lanes. Registrations are never cleaned
up and a stale lane still takes mail: `send` and `reply` deliver to it and
print `lane-mail: @x: registered but no live session (last seen <when>);
mail will wait` on stderr, exit status unchanged, so the sender knows the
mail may sit unread. The `lane-mail-register`
skill wraps registration and explains the listing.

Mail that concerns every session on the host (a full `/tmp`, a change of
account for new sessions) goes to `@all`, in `--to` or `--cc`:

```
lane-mail.sh send --from @ops --to @all --subject '/tmp is full' --body -
```

`@all` reaches every lane `lanes` lists as `live`, `stale` or `mailbox`,
except the sender's own lane and `@noreply`; never a remote lane or a peer.
The lanes are fixed when the message is sent and recorded in an
`X-Lane-Broadcast` header, while To/Cc keep the literal `@all`. Each lane's
`inbox`, watcher and hook see the message as if it named that lane, once
even when the lane is also named explicitly. A plain `reply` (reply-all)
drops `@all` and goes to the sender plus anyone the message named
explicitly; to answer everyone, reply with `--to @all` or `--cc @all`.
`@all` is local-only: `@all:<host>` is refused, and a message naming
`@all` and a remote `@lane:host` still reaches that lane, which does not
expand it. `register all` is refused. This is lane mail's `@all` only; the
fleet store's `@all` is the fleet's own list (below), and lane mail's rules
never apply there.

`register <lane> --dir <abs-path>` also remembers `<lane>` as the lane for
that project directory, and `lane-mail.sh lane-for <abs-path>` reads it
back. It prints nothing and exits 1 when no lane is remembered. The table
lives in `~/.local/state/fork-sandbox/lanes.json`, a flat JSON object keyed
by directory. `lane-mail.sh` writes it under a lock with an atomic rename,
so two sessions registering at once both land. Go through the two verbs,
never the file: a hand edit is a read-modify-write that can drop another
session's entry. The caller passes the directory because only the caller
knows its primary working directory. `$PWD` drifts.

A lane can carry a one-line description of what it owns, so a name like
`@alpha` is not taken to mean "anything alpha-related" when its owner means
one repo. Set it with `lane-mail.sh describe <lane> "<text>"` (`""` clears
it) or `lane-mail.sh register <lane> --about "<text>"`; registering without
`--about` keeps what is there. One line, at most 200 characters. It is
stored with the lane's mailbox (`agents/<lane>/about`), not with the session
registration, so it survives a handoff. It is the third `lanes` column
(empty when unset, and always empty for remote lanes and peers; descriptions
are not synced between hosts), and the lane-complete mod's prompt note
repeats it for each described lane a prompt mentions.

Sessions on one host can also share small pieces of state that are not
messages, such as which lane owns a pull request, through `lane-mail.sh
kv`: `get <key>` (`--json` adds the version), `set <key> <value>`
(`--if-version <v>` or `--if-absent` makes it conditional), `del <key>`
and `list [--prefix <p>]` (`--json` for key -> value). Lane mail never
interprets a key or a value, so a consumer brings its own key convention,
for example `pr:<org>/<repo>#<n>` -> `@<lane>`. Every write gets a new,
store-issued version; read with `get --json` and write back with
`--if-version` to change a value without losing a concurrent writer's
update (exit 3 means someone got there first: read again). Exit 1 means
the key is absent, 2 a usage or validation error, 4 a store I/O error
(never read 4 as "absent"). The store lives in
`<root>/kv`, is per host, and has no expiry or access control: any session
can overwrite any key. `lane-mail.sh --help` has the key and value rules.

### Lane mail between hosts

Sessions on different machines can mail each other's lanes, over the ssh
access the machines already have and nothing else: no listener, no daemon,
no synced directory. A session on host `alpha` runs

```
lane-mail.sh send --from @frontend --to @backend:beta --subject ... --body -
```

and `beta`'s `@backend` session is woken exactly as for a local send: `beta`'s
own watcher and unread-mail hook see a new message in `beta`'s own store.
It replies with `lane-mail.sh reply --from @backend --reply-to <id>` and the
reply lands in `alpha`'s store, threaded under the original.

**Wiring two hosts: `lane-mail-peer add`.** Both hosts need `install.sh`
run. Then, on host `alpha`, in a terminal, as yourself:

```
lane-mail-peer add beta beta.example.test        # alpha <-> beta, both ways
lane-mail-peer add beta beta.example.test --one-way
lane-mail-peer add beta beta.example.test --back-dest me@alpha.example.test
```

`add` reaches `beta` through your ordinary ssh login (it may prompt; those
setup connections are not BatchMode), wires the pair in both directions,
and proves each direction works. `beta` is an assertion: each host's name
is read from the host itself (`LANE_MAIL_PEER_NAME`, else its short
hostname), and `add` refuses if `beta` calls itself something else. The
second argument is how `alpha` reaches `beta`; `--back-dest` is how `beta`
reaches `alpha` (default: `alpha`'s `hostname -f`, with `beta`'s own login
name, so say `user@host` if that is not the account that should receive).
`--one-way` wires `alpha` to `beta` only.

The second argument is also the destination written to `alpha`'s peers file
and used by the probes, which must log in with the mail key. If you set the
peers file up by hand with a `Host` alias whose `IdentityFile` is the mail key,
`beta`'s forced command answers that login and setup cannot run through it:
`add` says so and changes nothing. Keep that alias as the second argument and
pass `--setup-dest <dest>`, a login that uses your ordinary key, for the setup
connections (`lane-mail-peer add beta beta-mail --setup-dest beta.example.test`).
It combines with `--back-dest` and `--one-way`.

Every check on both sides (names, that `beta` has fork-sandbox installed,
existing entries, conflicts) runs before either side is changed; a refusal
changes nothing. The edits are the manual steps listed under "What `add`
does" below, and each is idempotent: run `add` again and it reports that
nothing needed changing. A peers-file line with the same name but a different
destination, or a `LANE_MAIL_SSH` set to something else, is refused with both
values named; you decide, there is no `--force`.

It ends by pinging each wired direction through the real delivery path
(`LANE_MAIL_SSH`, BatchMode, `lane-mail-serve ping`) and checking the pong
names the expected host. During `add` only, the probe passes
`StrictHostKeyChecking=accept-new`, since `beta` may never have connected to
`alpha`, and prints the host key fingerprint it accepted; ordinary deliveries
keep ssh's default strict checking. It exits non-zero if any probe fails;
the changes stay in place and the report says what was changed and what
failed.

`lane-mail-peer` edits `authorized_keys`; it is the operator's command, not
for an agent to run, and must not be allowlisted (docs/permissions.md).

**Addresses.** `@lane` is a lane on this host; `@lane:host` is a lane on the
peer called `host` (lowercase alphanumeric, `-` and `.`). A host knows its
own peer name — `LANE_MAIL_PEER_NAME` in `~/.config/fork-sandbox/lane-mail.env`,
default the short hostname, lowercased. A store rewrites an address that
names its own host to the bare form, so `@lane:alpha` on `alpha` *is*
`@lane`; inboxes, `seen` and watchers only ever see bare names. `inbox` and
`seen` are always this host's: there is no way to read a remote inbox.

**What a send does.** Only `send`/`reply` with a recipient on another host
(for a reply, including one inherited from the parent by reply-all) take this
path; everything else is unchanged.

1. Each remote host must be in the **peers file**,
   `~/.config/fork-sandbox/lane-mail-peers`: one `<peer> <ssh destination>`
   per line, `#` comments, nothing after the destination.

   ```
   # peer   ssh destination (anything `ssh` accepts: user@host or a Host alias)
   beta     lane@beta.example.test
   ```

   A host that is not listed is an error that names the file; nothing is sent.
   The name you give a peer here must be exactly that host's own peer name
   (its `LANE_MAIL_PEER_NAME`, or its short hostname if unset). The receiver
   only accepts a message that has a recipient it recognises as itself, so a
   differing name is refused as a failed delivery ("no To/Cc address is a lane
   on this host") and leaves no local copy. Set `LANE_MAIL_PEER_NAME` on the
   receiving host to match the name its peers use for it.
2. The message is built once, in portable form (every bare address qualified
   with this host's name, so it means the same on the far side), and delivered
   to each remote host with
   `ssh -o BatchMode=yes -o ConnectTimeout=10 <destination> lane-mail-serve deliver`,
   the message on stdin. `LANE_MAIL_SSH` (the ssh command) and
   `LANE_MAIL_SSH_TIMEOUT` (seconds) in `lane-mail.env` override the defaults.
3. Only after every delivery succeeded is the same message — same message id,
   thread id and headers — stored locally. Every message of a cross-host
   thread therefore lands in both stores, so `show`, `tree` and
   `reply --reply-to` work on either side. The two copies differ only in how
   a host-qualified address reads from each side (the stored `To: @x` on the
   receiving side is `To: @x:beta` in the sender's copy).

A failure — an unreachable peer, an ssh error, the far side refusing —
exits non-zero with the reason and writes nothing locally; with several
hosts, hosts delivered before the failure are named. There is no retry queue:
re-send. A cross-host message carries no grants or review target (refused);
`--from` must be a lane on this host (a send without `--from` passes: its
`@noreply` is qualified with this host). It does carry `--attach` — see
"Attachments" below.

**Attachments.** `send`/`reply --attach` works cross-host too, carried as a
bundle on the same stdin stream `deliver` already reads — no second ssh
connection, no new forced-command verb. `--emit` with no `--attach` prints
exactly what it always printed, byte for byte; with one or more, it prints
a `LANE-MAIL-BUNDLE 1` instead:

```
LANE-MAIL-BUNDLE 1
message <N>
<N bytes: the plain message, exactly as --emit prints it with no attachments>
attachment <basename> <size> <sha256-hex>
<size bytes: the attachment, verbatim>
... one attachment frame per X-Attachment header, in header order ...
end
```

Every frame line ends with `\n`; every payload (the message, each
attachment) is followed by exactly one `\n` before the next frame line.
`ingest` reads this strictly: a declared size must be met exactly, the
sha256 must match, at most 8 attachments and at least one (a
zero-attachment bundle is refused — send a plain message instead), `end`
with nothing after it. A basename must be non-empty, at most 255 bytes, not
`.` or `..`, hold no `/` or control character, and not start with `-` — the
sender checks this too, so a bad basename fails before ssh runs rather than
at the far side. The message's `X-Attachment` headers must match the
bundle's attachment frames exactly: same basenames, same order, same count.
Collisions follow the same rule as a local `--attach`: a basename already
staged with different content refuses the whole message; identical content
is accepted and reused; two frames in one bundle sharing a basename follow
the same rule against each other. Everything is staged in a scratch
location on the receiving store's own filesystem and moved into place only
after every frame validates, with the message written last — a reader who
sees the message already sees its attachments, and a refused bundle leaves
the store exactly as it was, including no thread dir left behind for a
message that would have opened a new thread.

A receiver whose fork-sandbox predates bundle support refuses it one of two
ways, depending on size: its `ingest` checks the raw byte count before it
ever parses headers, so a bundle over the 1 MiB plain-message cap (the
common case once an attachment is involved) gets the generic "message is
over the ... byte cap" refusal; a bundle at or under that size reaches
header parsing, where the bundle's first line (no colon) gets the ordinary
"malformed header line" error instead. `lane-mail.sh` recognizes both and
turns either into an error naming the upgrade the far host needs, and
stores nothing locally either way.

**What `add` does, by hand.** For each direction, from the sending host `S`
to the receiving host `R`:

1. On `S`, a mail key, one per host and reused for every peer:
   `ssh-keygen -t ed25519 -N '' -C lane-mail@<S> -f ~/.ssh/lane-mail`
   (created only if missing, never overwritten; no passphrase because
   deliveries are unattended).
2. On `S`, in `lane-mail.env`, `LANE_MAIL_SSH=ssh -i <absolute path of that
   key> -o IdentitiesOnly=yes`. The value is split on whitespace with no tilde
   expansion, so the path must be absolute. `~/.ssh/config` is not touched.
3. On `S`, the peers-file line for `R` (see "What a send does").
4. On `R`, the receiving line, below.

**The receiving host.** Add one line to `~/.ssh/authorized_keys`
on the host that will *receive* from `alpha`, using a key that `alpha` has
for it:

```
command="lane-mail-serve --peer alpha",restrict ssh-ed25519 AAAA... lane-mail@alpha
```

`alpha` is the sender's own peer name, and the entry for this host in
`alpha`'s peers file must be this host's own peer name (see above). `add`
writes the absolute install path, `~/.claude/scripts/lane-mail-serve` as that
host's `$HOME` spells it, rather than a path into a checkout, so moving the
checkout does not break the line; by hand, use that path unless
`lane-mail-serve` is on the `PATH` a non-interactive ssh login gets.
`install.sh` puts the script on `PATH` but never edits `authorized_keys` or any
ssh config; `lane-mail-peer add` does, when you run it. The sender needs the
mirror-image peers-file entry, and the receiving host needs a key of its own
and an entry pointing back before it can reply: `add` does both directions
unless `--one-way`.

**Trust model.** The key grants "drop mail here" and never a shell:

- `restrict` turns off forwarding, a pty and everything else; the forced
  command replaces whatever the client asked to run.
- `lane-mail-serve` takes its verb from `SSH_ORIGINAL_COMMAND` and accepts
  exactly two: `deliver`, and `ping`, which reads and writes nothing and
  answers `pong <this host's peer name>`. Nothing reads an inbox, lists, or
  runs anything; any other request, an empty one (an interactive login) or
  trailing arguments is refused with a one-line error.
- It writes only to the fixed lane-mail root. The root is a constant, not an
  argument or an environment variable, and the message is bounded to 1 MiB,
  header- and id-validated, and refused if its id already exists.
- **Sender identity is stamped, not trusted.** The forced command's `--peer`
  argument is the only source of the sender's host. The message's `From` must
  name that host (a bare `From` is qualified with it, anything else is
  refused) and bare `To`/`Cc` addresses are qualified with it too. A sender
  picks its lane name but can never speak for another host.
- The reserved headers `X-Upstream-*`, `X-Review-Target*` and `X-Version`
  never cross. `X-Attachment` crosses only as part of a bundle, and only
  when it matches the bundle's attachment frames exactly (see
  "Attachments" above); a plain message still refuses it outright.

A peer holding a key can fill the receiver's lane-mail store with mail under
its own host name; the forced command bounds that to the lane-mail root, and
adding the key is the decision to trust that peer. A peer you do not trust
that far is pinned to a list of lanes instead (below).

**A restricted peer: `--allow-to`.** The forced command can also name the
only local lanes the peer may write to:

```
command="lane-mail-serve --peer beta --allow-to helper",restrict ssh-ed25519 AAAA... lane-mail@beta
```

With it, a delivered message (plain or bundle) is stored only if every `To`
and `Cc` address is one of the listed lanes on this host, after the usual
qualification (so `@helper:<this host>` on the wire; a bare `@helper` is in
the sender's frame and names *its* lane). Any other recipient -- another
local lane, `@all`, a lane on any other host -- refuses the whole message
(nothing stored, exit 1, one stderr line naming the first refused address),
and an `X-Lane-Broadcast` header is refused outright, so nothing the inbox
reads can surface the message in an unlisted lane. This is for a host in a
separate world, such as another person's sessions, whose only legitimate
need is one lane here: reaching any other lane would break the isolation
between the two worlds even though `From` is already forced to the peer.
The value is a comma-separated list of bare lane names (a leading `@` is
allowed); `all`, `noreply`, a malformed list or a second `--allow-to` is
refused as a request (exit 2). `ping` is unaffected. `lane-mail-peer add`
does not write this option -- it is for trusted peers -- so write a
restricted peer's line by hand. The fleet store and its
postmaster are untouched: they never route `@lane:host`, and a thread
addressing one is treated like any name the postmaster cannot resolve.

## The fleet registry

`fork-sandbox fleet` answers "who are the agents, and what seat does each
one run on". It has two sources of truth, machine config winning over
content.

**Persona files**, `<personas-dir>/<name>.md`
(`$FORK_SANDBOX_PERSONAS_DIR`, default
`~/.config/fork-sandbox/personas`): a markdown body — the agent's
standing instructions, opaque to the registry — with optional YAML
frontmatter carrying `description`, `harness`, `model`, `network`
(`pinned` or `sealed`), `thinking`, `wake-on-cc`, `triage`, `preset` and
`protocol`.

`thinking` means what the harness makes of it. A pi seat wakes with
`--pi-args "--thinking <value>"`. A claude seat (including one with no
harness set) wakes with `--effort <value>`, so the value must be one of
`low`, `medium`, `high`, `xhigh` or `max`; `fleet check` refuses anything
else, and refuses `thinking` on a claude seat that also has a `preset`.
A codex seat ignores it. On a composed seat (`pipelines:`, below) only
fleet.yaml's `thinking` counts, as the effort of its code and plan
segments.

```markdown
---
description: reads patches like a maintainer, slow to approve
harness: claude
model: opus
---

You are a kernel maintainer reviewing a patch series. Be specific...
```

**The fleet file** (`$FORK_SANDBOX_FLEET_FILE`, default
`~/.config/fork-sandbox/fleet.yaml`): a YAML mapping of `agents` and
`lists`.

```yaml
agents:
  reviewer:
    persona: reviewer.md      # a filename under personas-dir, never a path
    model: opus
  scribe:
    harness: pi
    network: sealed
  watcher:
    wake-on-cc: false          # never wakes on a Cc, only on To:
  skeptic:
    triage: false              # Cc wake always spawns, skips the classifier
  alice:
    wake-when: ready            # a spawn of alice asks wake-when.ready first (rule 5)
  auditor:
    on-silence: flag            # a clean wake that posts nothing flags the thread
  second-opinion:
    on-failure: note            # advisory: its failures are noted, never flagged
  notifier:
    handler: exec              # a deterministic script seat, not an LLM
    command: notify-slack       # bare name, resolved under $FORK_SANDBOX_HANDLERS_DIR
  archivist:
    preset: nightly             # names $PRESETS_DIR/nightly.yaml, same
                                 # resolution chain as fork-sandbox.sh's --preset
  critic:
    protocol: reviewer          # appends <prompts-dir>/protocol-reviewer.md
                                 # to the persona body in every wake handoff
  author:
    pipelines:                  # a composed seat: size -> --pipeline spec
      default: copus1-ropus1
      xs: csonnet1-ropus1
      l: pfable1-copus1-ropus3
    wake-when: sized            # the gate may pick the row (rule 5)
    review-brief: author-review.txt   # appended to every review/fix/maintain leg
    finalize: author-finalize.sh      # runs after the last leg
lists:
  crew:
    members: [reviewer, scribe, watcher]
```

**Handler seats** (`handler: exec`): a script seat instead of an LLM seat.
`command` (a bare name, never a path — resolved against
`$FORK_SANDBOX_HANDLERS_DIR`, default `~/.config/fork-sandbox/handlers`,
and required to exist, be a regular file, and be executable both at
`fleet check` time and again at wake time) is then required, and none of
`harness`/`model`/`network`/`thinking`/`triage`/`persona`/`refresh-at`/`preset`/`protocol`
may be set on the same agent — in fleet.yaml or in the seat's own
`<name>.md` frontmatter alike — since those tune an LLM seat, which a
handler is not. `wake-on-cc` still applies: it governs whether the seat wakes on a
Cc at all, independent of whether the wake is an LLM spawn or a handler
run. A handler seat is invoked synchronously, inline in the postmaster's
deliver pass — see `fork-sandbox-postmaster.sh --help` for the wake
contract (`FS_HANDLER_*` environment, stdin, timeout, and reply harvest,
which is identical to an LLM wake's).

A `preset:` override (fleet.yaml or persona frontmatter, same precedence
as every other LLM-seat field) names a
`$PRESETS_DIR/<name>.yaml` (default `~/.config/fork-sandbox/presets`,
overridable via `$FORK_SANDBOX_PRESETS_DIR` or `$FORK_SANDBOX_CONFIG_DIR`
— the same chain `fork-sandbox.sh`'s own `--preset` flag resolves
against) that the postmaster passes as `--preset <name>` at spawn time.
`check` requires the named file to exist; it does not validate the
preset's own contents (`fork-sandbox.sh` does that at spawn time). See
docs/presets.md for the preset file format.

A `pipelines:` table (fleet.yaml only) makes the seat a **composed
seat**: every wake runs a whole `--pipeline` spec (docs/presets.md) instead
of one session. Keys are size tokens (`^[a-z][a-z0-9-]{0,15}$`), values
inline specs; `default` is required. `fleet check` compiles every spec with
the same compiler `--pipeline` uses, and refuses one that does not hold at
least one `c` and one `r` segment: a composed seat never runs code
unreviewed. The seat may not set `preset`, `harness` or `model` in
fleet.yaml: the spec names every step's harness and model. fleet.yaml
`thinking` **is** allowed beside `pipelines:`, with one meaning: the
reasoning effort of the **code and plan segments** of whichever row a wake
runs (and of the fix legs, which ride the code seat). It is passed as
`--effort <level>` on every wake of the seat, so it takes the `--effort`
vocabulary (`low`, `medium`, `high`, `xhigh`, `max`); review and maintain
segments keep their own `high` default. `fleet check` refuses a row whose
code or plan segment sits on a harness with no effort (codex, pi), naming
the row and the segment, and `fleet resolve` prints the value on the
thinking line. Without it a composed wake carries no `--effort`. The
persona frontmatter's values for `preset`, `harness`, `model` and
`thinking` are **ignored** for a composed seat (by `fleet check`, `fleet
resolve` and the postmaster's wakes alike), not refused, so a shared
persona carrying `harness: claude` / `model: opus` / `thinking: high`
defaults still works as a composed seat and never silently sets its
effort; every other frontmatter field resolves as usual. Both backends accept it. Which row a wake runs
is the wake-when gate's choice (rule 5's `FS_HOOK_PIPELINE_SIZE_FILE`),
`default` otherwise. Two companion keys, fleet.yaml only and valid only
alongside `pipelines:`, each name a file directly under the personas
directory (a bare name, required to exist; avoid a `.md` name, which would
also make a bare-persona agent): `review-brief:` is passed as
`--review-brief`, appended to every review, fix and maintain leg's prompt
(the caller's instructions for every leg after the code leg), and
`finalize:` as `--finalize-script`, run after the pipeline's last leg (see
"The wake").

A `protocol:` override (fleet.yaml or persona frontmatter, same
precedence as every other LLM-seat field) names a shared block of
protocol text — reply format, verdict tags and the like — so personas
that share one stop each carrying a copy that drifts. The value is a
bare name, never a path (the same shape rule as `persona:`), and the
file is `<prompts-dir>/protocol-<name>.md`: flat, because the prompts
directory ships to a cluster postmaster as a ConfigMap, which holds no
subdirectories. `<prompts-dir>` is the directory the fleet kit overlay
is read from (`$FORK_SANDBOX_PROMPTS_DIR`, else
`$FORK_SANDBOX_CONFIG_DIR/prompts`, else `~/.config/fork-sandbox/prompts`;
see [prompt-overlays.md](prompt-overlays.md)). `check` refuses a seat
whose protocol file does not exist, naming the seat and the path, and
refuses the field on a handler seat. In the wake handoff the file's
bytes go immediately after the persona body and before the blank line
that follows it, **verbatim**: no frontmatter stripping (a protocol file
that starts with `---` prints that line too), no trimming, no separator.
So a persona body ending in a newline plus a protocol file starting
with a blank line renders byte for byte as one undivided persona holding
both did, and a seat with no `protocol` gets exactly the handoff it
always got.

Precedence per field is **fleet.yaml entry, then persona frontmatter,
then empty** — `wake-on-cc` included, so a fleet.yaml override wins over
whatever the persona file says. The registry reports what is configured
and applies no defaults of its own — an agent may resolve with every
field empty, and that is valid output, not an error. Whoever consults
the registry owns the defaulting policy: for `wake-on-cc`, that consumer
is the postmaster, and it treats empty the same as any value other than
the literal string `false` — only `wake-on-cc: false` suppresses a Cc
wake.

A bare `<name>.md` in the personas directory makes `name` an agent on its
own, with no fleet-file entry needed. A `persona:` override names a file
directly under the personas directory, not a path.

`all` and `operator` are reserved names: no agent or list, in fleet.yaml
or as a bare persona file, may take either. `@all` is a built-in list
that always expands to every agent in the fleet (fleet.yaml agents plus
bare `<name>.md` personas), with no `lists:` entry of its own. `operator`
is reserved because every documented `mail send`/`mail reply` sends
operator mail as the literal address `@operator`, which rule 1 (below)
and the fleet kit both give special authority to.

`network: sealed` is legal only against `harness: pi`, and is checked
both within one document and against the merged result — either document
can be individually valid and still combine into an illegal seat. The
one-word spelling `pi-local` that presets accept is deliberately refused
here; the registry takes the two-axis form only.

An optional top-level `triage:` block configures the wake classifier's
own sandbox seat (see "The Cc triage gate" below) — `harness` and
`model` only, defaulted from an empty block to `harness: claude`. There
is no `network` key: the classifier's own launch path fixes its egress
by harness (sealed for pi, pinned for claude) with nothing left to
configure, so the field does not exist rather than existing and lying
about what runs. `harness` here takes only `claude` or `pi` — narrower
than a per-agent seat's `claude`/`pi`/`codex`, since only two are wired
up as classifier launchers; naming `codex` is refused by `check`, not
silently run as claude.

```yaml
triage:
  harness: pi
  model: qwen2.5-coder
agents:
  reviewer: {}
```

Presence of the key (even `triage: {}`) turns triage on fleet-wide;
absence of the key entirely means no Cc wake is ever gated.

A per-agent `wake-when: <suffix>` guards every spawn of that seat with a
site-supplied executable, `wake-when.<suffix>` in the hooks dir (routing
rule 5 below says when it runs and what its exit codes mean). It is
fleet.yaml-only, like `grant`: a persona file naming it is refused as an
unknown key. The suffix matches `^[a-z0-9][a-z0-9._-]*$`; whether the
executable exists is the postmaster's question at spawn time, not
`check`'s, and a missing one fails open. Any seat may carry it, a
handler seat included.

A per-agent `on-silence: flag` (or `retry`, below) says that every wake of the seat owes a
reply. A wake of such a seat that exits 0 having written no reply file
flags the thread `silent-wake`, unless the seat already replied on the
run's review target; see "Silent wakes" under "Replies". Leave it
unset on a seat whose protocol allows a silent wake (a reviewer told to
stay quiet until others answer, say): unset, a clean exit with an empty
outbox is a valid outcome. It is fleet.yaml-only and LLM-only: a persona
file naming it is refused as an unknown key, and so is a handler seat
carrying it. `flag` and `retry` are the values; `retry` does what `flag`
does and adds the one re-wake described under "Silent wakes".

A per-agent `on-failure: note` makes a seat advisory: a failure the
postmaster attributes to that seat (a crashed, dead or silent wake, a
discarded reply, crash-retry exhaustion, a failed spawn) emits a `note`
event and adds a line to the thread's "seat notes:" in `status` instead
of flagging the thread, while retries and budgets run exactly as before;
thread-level flags (hops, budget, review target) still flag. `flag`, the
default, keeps today's behaviour. It is fleet.yaml-only, any seat may
carry it, and operator mail clears a thread's notes along with its flag.

A note carries a keyword, never the reason text; it is the `reason` of the
note's `note` event, its "seat notes:" line and its `seat_notes` entry in
`status --thread --json` (see "Status"). The set is stable:

- `wake-exit` — the wake exited non-zero (or found no credential headroom)
- `no-summary` — the wake died without a `summary.json`
- `run-vanished` — the run dir disappeared
- `silent-wake` — an `on-silence` seat's clean wake posted nothing
- `malformed-reply` — a reply file was discarded as malformed
- `review-target` — a reply's `Version:` was refused
- `retry-exhausted` — the crash retries ran out
- `k8s-timeout` — a Kubernetes wake timed out waiting on its Job
- `k8s-failure-streak` — the seat stopped after consecutive Kubernetes failures
- `no-grant` — a `grant: required` Kubernetes seat had no grant
- `spawn-failed` — the wake could not be launched
- `snapshot-failed` — the wake's thread snapshot could not be written
- `handoff-render-failed` — the wake's handoff could not be rendered
- `route-interrupted` — routing woke no run for the seat after its attempts
- `dead-review` — a composed wake's review or maintain step died (its `summary.json` records `dead_step`); its reply was not posted and the on-failure retry applies (see "Composed seats")
- `finalize-refused` — a composed wake's finalize step failed; its work is held (see "Composed seats"). A cover-only retry's release leaves it standing
- `handler-exit`, `handler-timeout` — a handler seat's command failed or timed out
- `handler-bad-command`, `handler-missing`, `handler-not-regular`,
  `handler-not-executable`, `render-failed` — a handler seat could not be run

An optional top-level `budget-reserve:` block holds back the last spawns
of a thread's budget for named seats (routing rule 3 below):

```yaml
budget-reserve:
  spawns: 4
  agents: [scribe]
agents:
  scribe: {}
```

`spawns` is a positive integer and `agents` a non-empty list of agents
declared in the fleet file; a list name, a reserved name (`all`,
`operator`) or an unknown key inside the block is refused by `check`.
Absence of the block means no reserve. `deliver` refuses to start (exit
2) when `spawns` is not smaller than the thread budget, since every
other seat would be refused from a thread's first message.

### Verbs

```bash
fork-sandbox fleet check              # validate everything, report every error
fork-sandbox fleet resolve <name>     # twenty-three lines: harness, model,
                                      # thinking, network, persona-path,
                                      # description, wake-on-cc, refresh-at,
                                      # triage, preset, handler, command,
                                      # backend, endpoint, grant,
                                      # review-target, wake-when, services,
                                      # on-silence, protocol, pipelines
                                      # (`key=spec ...`), review-brief and
                                      # finalize (full paths)
fork-sandbox fleet resolve-on-failure <name>
                                      # one line: flag or note (flag when unset)
fork-sandbox fleet resolve-triage     # two lines: harness, model, for the
                                      # top-level triage: block (see above);
                                      # every line empty when there is none
fork-sandbox fleet resolve-budget-reserve
                                      # two lines: spawns, and the comma-joined
                                      # agents, for the top-level
                                      # budget-reserve: block; both empty when
                                      # there is none
fork-sandbox fleet expand @crew,@ci   # a list becomes its members, deduped
fork-sandbox fleet roster             # human-readable summary
fork-sandbox fleet teardown <agent> [--thread <id>]
fork-sandbox fleet teardown --all     # destroy persistent (thread, agent)
                                      # seat state: the workspace clone, the
                                      # session record, the session state dir
```

`check` accumulates every error across the fleet file and every persona
it declares — addressed by path, like `agents.reviewer.modle` — rather
than stopping at the first. `resolve` always prints exactly twenty-three lines;
an unconfigured field is an empty line, never a missing one. A new field
is only ever appended as the last line, so a reader that picks a line by
its position keeps working.

`teardown` is how an operator reclaims a seat's persistent state (the
`workspaces/`, `sessions/` and `state/` rows in the table above) once a
thread is done with it — nothing else ever removes them. `<agent>` alone
tears down every thread that agent has a seat on; `--thread` narrows to
one seat; `--all` tears down every seat found. It refuses, by name, any
seat with a live, not-yet-harvested run rather than pull a workspace out
from under a running sandbox.

A missing fleet file is not an error by itself: `resolve` and `expand` of
a bare agent still work from persona files alone, which makes a personas
directory with no fleet file a valid fleet of unlisted agents. `check`
and `roster` report on the fleet file as a whole and require it.

### Lists expand at routing time, never in the archive

`expand` turns `@crew` into its members *at the moment it is called*. A
message already in the store keeps whatever address it was sent to, list
or agent, unexpanded — exactly as a real mailing-list archive keeps
`To: list@example.com` rather than rewriting it to every subscriber.
Change a list's membership and past mail is unaffected; future routing
uses the new membership.

## Per-thread k8s grants

A `backend: k8s` seat (see "The fleet registry" above) runs its wake as a
Kubernetes Job reviewing a per-thread preview environment, so it needs a
per-thread egress grant: which cluster namespace(s)/ports it may reach,
which host:port probes to run, and optionally a read-only context
directory or a labeled Kubernetes Secret. Those values differ per thread and so cannot live in
fleet.yaml; they live in a grant file instead, keyed by thread.

Three fleet.yaml-only keys mark a seat this way and configure it (persona
frontmatter refuses all three — a seat must not know its own backend). A
fourth, `review-target`, is fleet.yaml-only for the same reason — a seat
must not know it is the one moving a thread's shared review target — and
is legal on either backend; see "The review target" below for what `sets`
and `follow` mean:

| key | values | rule |
|---|---|---|
| `backend` | `local` (default when absent) or `k8s` | anything else refused |
| `endpoint` | RFC 1123 label (`^[a-z0-9]([a-z0-9-]*[a-z0-9])?$`) | only with `backend: k8s` |
| `grant` | the literal string `required` | only with `backend: k8s` |
| `review-target` | the literal string `sets` or `follow` | at most one seat per fleet may be `sets` |

`services` (fleet.yaml-only, a YAML boolean, any backend) set to `false`
wakes the seat with `--no-services`: no per-run services and no
provision-ro binds. Left unset, a local seat gets the project's services
like any run, and a k8s seat falls back to `K8S_POSTMASTER_SEAT_SERVICES`
in `k8s.env`. It is also how a seat opts out of a thread's
`--services-env` (see "A thread's services-hook environment" below).

`refresh-at` works on a `backend: k8s` claude seat exactly as on a local one
(it is forwarded as `--refresh-at`); on a pi seat it is accepted and ignored,
since it may arrive from repo persona frontmatter the machine cannot unset.

### The `grant` verb

```bash
fork-sandbox-mail.sh grant <thread-id> [--allow-namespace NS[:PORT]]...
                              [--reach-probe HOST:PORT]...
                              [--host-alias IP=HOST[,HOST...]]...
                              [--seat-resources SEAT=cpu=QTY[,memory=QTY]]...
                              [--context-ro DIR] [--context-secret NAME]
fork-sandbox-mail.sh grant <thread-id> --clear
fork-sandbox-mail.sh grant <thread-id> --show [--json]
```

The value form writes (or replaces) the grant for an existing thread;
`--clear` removes it (idempotent — exit 0 whether or not one existed);
`--show` prints it back, plain or as one JSON object with `--json`. Every
value is validated by `fork-sandbox-k8s.sh check-grant` before anything is
written — see "Checking a grant ahead of time: `check-grant`" in
docs/kubernetes-runs.md for the pairing rule, the per-probe checks and the
exit codes (0 ok, 1 usage/unknown thread, 2 refused value); `grant` shares
that exact behavior rather than re-checking anything itself.

`--context-secret NAME` mounts a Kubernetes Secret read-only at
`/work/context` in the seat's pod. `check-grant` checks the name, refuses
reserved names, and refuses it together with `--context-ro`; the
Secret's labels are checked when the seat is submitted. See "Getting a
Secret in: --context-secret" in docs/kubernetes-runs.md. `grant --show
--json` reports it as `context_secret`, `null` when absent.

`--host-alias IP=HOST[,HOST...]`, repeatable, adds a `spec.hostAliases`
entry to every k8s seat pod woken on the thread, so the seat can reach a
granted Service by a public name. See "Pod host aliases: --host-alias" in
docs/kubernetes-runs.md. `grant --show --json` reports the values as
`host_alias`, `[]` when absent.

`--seat-resources SEAT=cpu=QTY[,memory=QTY]`, repeatable, one flag per seat,
sets the cpu and/or memory of the k8s wakes of the one seat it names, each
value as both request and limit; every other seat keeps the namespace
default. A quantity above the namespace `LimitRange` max is refused here,
not at pod creation. See "One seat's cpu and memory" in
docs/kubernetes-runs.md. `grant --show --json` reports the values as
`seat_resources`, `[]` when absent.

`mail send` accepts the same six flags to grant a brand-new thread at
creation time; the check runs before the thread is created, so a refused
value leaves nothing behind. `mail reply` refuses all six — a grant
applies only at thread creation, never on an existing thread (use the
`grant` verb for that instead).

`mail send --no-grant` is the opposite choice at creation time: it stamps
`X-Grant: none` on the root (see the header contract) and means the thread
has no environment at all. It is refused together with any of the six
grant flags. `grant <thread-id> <values>` then refuses that thread (exit 2,
saying it was opened with `--no-grant`); `--show` and `--clear` keep
working. If a grant file nonetheless exists for such a thread (placed by
hand), the postmaster ignores it for every k8s seat — nothing is
forwarded — and emits `grant-ignored thread=<8>` on each k8s wake.

`mail send --grant-pending` is the in-between choice: it stamps `X-Grant:
pending` on the root and means "the environment is on its way". A CI that
opens the review thread as soon as checks pass, and grants it only once a
preview environment is up, sends the root this way so the seats that need
no grant start at once and the ones that do wait without flagging. It is
refused together with `--no-grant` and with any of the six grant flags,
and on `reply`; `grant <thread-id> <values>` works on such a thread as on
any other, and is what ends the wait.

### A thread's context bundle: `context-upload`

```bash
fork-sandbox-mail.sh context-upload <thread-id> --tar FILE
fork-sandbox-mail.sh context-upload <thread-id> --clear
```

A thread's seats can be handed a read-only directory of files without a
host path: the caller uploads a tar, and the store keeps it, extracted, as
the thread's **context bundle** at
`$MAIL_ROOT/.postmaster/context/<thread-id>/`. The usual use is a bundle of
Python wheels the seats install offline, since seat pods have no internet.
Over the mail API it is the only way to do this (`--context-ro` is refused
there): `fork-sandbox mail --remote context-upload <thread-id> --tar FILE`
streams the tar to the server's upload endpoint (see docs/mail-api.md).

The bundle belongs to the thread, not to its grant, and is not a grant: it
neither satisfies nor causes a `grant: required` hold. When the postmaster
spawns a `backend: k8s` seat on the thread:

- a grant's own `--context-ro` wins when set, and the bundle is not used;
- otherwise the bundle, when there is one, is passed as `--context-ro`,
  exactly as a grant's directory would be (mounted read-only at
  `/work/context`). What is passed is a copy taken into the wake's own
  directory under `$FORK_SANDBOX_POSTMASTER_K8S_WAKE_ROOT` (which, like any
  `--context-ro`, must sit under `/var/tmp/claude-scratch/forks/`), so a
  later re-upload or removal never changes a submit in flight;
- a thread with neither gets no `--context-ro`, as before.

Local seats do not get the bundle.

Rules:

- The thread must exist and must not be closed (`X-Upstream-State:
  closed`): an upload to a closed thread is refused (exit 1), since no seat
  spawns there. The tar goes through
  `fork-sandbox-k8s-context-extract.sh`, the same guard a pod runs on a
  pushed context: an archive holding a symlink or hard link, a device,
  FIFO or socket, an absolute path, or a `..` component is refused whole
  (exit 1) and nothing changes on disk — the previous bundle, if any, stays
  as it was.
- Every extracted entry is given owner read/write (and search, for a
  directory) and loses group and other write, so a member's own mode cannot
  leave the bundle unreadable to the push or unremovable.
- Extraction goes into a fresh directory beside the bundle, which is then
  renamed into place under a lock the postmaster's copy also takes, so a
  seat spawning mid-upload gets the old bundle or the new one, never part of
  either. A re-upload replaces the bundle wholesale.
- `--clear` removes the bundle (exit 0 whether or not there was one). The
  postmaster removes it too when the thread is closed
  (`X-Upstream-State: closed`, see "Upstream closed" below), with a
  `context-bundle-removed thread=<8>` event; reopening the thread does not
  bring it back.
- A bundle is a `--context-ro`, which cannot be combined with
  `--context-secret`: `context-upload` on a thread whose grant names
  `--context-secret` is refused (exit 2), and so is `grant --context-secret`
  on a thread that holds a bundle (exit 2). A pair placed by hand anyway is
  resolved at spawn in favour of the Secret, with a
  `context-bundle-ignored thread=<8> reason=context-secret` event.

Two caps, both read from the environment of whoever runs the verb (on a
postmaster host, the postmaster's environment; over the API, the server's),
refuse an upload before the bundle changes, with an error naming the cap and
its key (exit 1):

| key | default | what it caps |
|---|---|---|
| `FORK_SANDBOX_CONTEXT_UPLOAD_MAX_BYTES` | 268435456 (256 MiB) | one upload's tar stream |
| `FORK_SANDBOX_CONTEXT_TOTAL_MAX_BYTES` | 4294967296 (4 GiB) | every thread's bundle together, by `du -sb`; the bundle being replaced counts as freed, and `--clear` or a close frees it |

The per-upload default is the cap the k8s submit applies when it pushes a
`--context-ro` directory into a pod (`CONTEXT_MAX_BYTES`, 256 MiB), and it
is also the maximum: a larger value is refused by name. Because an accepted
bundle must never fail at push, the extracted bundle is also checked the
way the submit will see it — re-tarred, it must fit the per-upload cap, in
at most 20000 entries (the pod-side extractor's entry cap). A compressed
tar can pass the stream cap and fail that check; it is refused all the same.
The total cap is checked against the tar's size before anything is written,
then against the extracted bundle's size before it is renamed into place.

### The grant file as a read contract

Path: `$MAIL_ROOT/.postmaster/grants/<thread-id>.env`. Written atomically
(mktemp in the same directory, then `mv`), so a reader never observes a
partial file. The body is `check-grant`'s stdout verbatim: repeatable
`ALLOW_NAMESPACE=<value>`, `REACH_PROBE=<value>`, `HOST_ALIAS=<value>` and
`SEAT_RESOURCES=<value>` lines, one per flag, in that order and in the order given, values exactly as given (not normalized), plus a trailing
`CONTEXT_RO=<realpath>` line only when `--context-ro` was given, then a
trailing `CONTEXT_SECRET=<name>` line only when `--context-secret` was
given (always the last line). The postmaster forwards it to a k8s seat as
`--context-secret <name>`.
A `SEAT_RESOURCES=<seat>=<cpu/memory>` line is the one per-seat line: the
postmaster forwards its part after `<seat>=` as `--agent-resources` only to
the wakes of the seat it names, and to no other seat.

This file applies only to `backend: k8s` seats; a local seat on the same
thread has nothing that reads it and ignores it by construction.

### Cluster seats

Mark a seat this way with `backend: k8s` in fleet.yaml (see the table
above) — everything else about routing, hops, the thread budget, and the
reply harvest format is unchanged from a local seat; the fleet must not be
able to tell which backend woke it.

A k8s wake still runs as one `fork-sandbox.sh --k8s` launch under
`fork-sandbox-k8s-wake.sh`, the postmaster's async wrapper for it (see
that script's own header). A k8s seat keeps **one conversation** across
wakes, the same way a local seat does:
`--session-state`/`--resume-session`/`--session-id` are forwarded (the
same host-side transcript store `fork-sandbox-k8s-entrypoint.sh` binds
into the pod), and its wake picks up a `--checkout` too — the thread's
own append-only run history is walked back to the newest run for this
same agent, on EITHER backend, whose branch still resolves in the
project repo, so a k8s wake resumes from that branch instead of always
starting fresh from HEAD (a local seat gets this for free from its own
persistent `--clone-dir`; a k8s seat's clone is fresh every wake, so this
is how it gets the same lineage). `--clone-dir` is still refused outright
with `--k8s` — no durable per-seat clone on k8s yet. A k8s claude seat
refreshes like a local one (`--refresh-at`, on by default): a wake that fills
its context chains fresh continuation sessions inside the same pod, and the
next wake resumes the LAST continuation's transcript, since continuations
still write the session store and the snapshot follows the last one. A few
accepted limits: a seat
switching backend mid-thread is not "fixed" (a k8s-to-local resume starts
from the local clone's own HEAD and ignores intervening k8s branches; a
claude transcript may not resume across that switch at all, since the
project slug differs; a local run left `fetched: NO` holds commits a
later k8s wake will not see); and a transcript store over 256 MiB loses
k8s continuity (warned about, not enforced). It also gets **no live
delivery**: a message addressed to an agent already running a k8s wake
just pends, the same fallback a non-claude harness gets locally (see "The
wake" below) — there is no inbox hook to write a banner into mid-Job.

A `grant: required` seat with no grant file yet for a thread **holds**
instead of failing: the message itself still routes normally (Cc triage
already ran), only that one seat waits, flagged once with reason
`no grant for k8s seat <agent>: <message-id>` (keyword `no-grant`) — or,
when the root carries `X-Grant: pending` (`mail send --grant-pending`),
not flagged at all while the grant is pending: the hold is recorded
(`QUIET=1`, a `refuse ... reason=grant-pending` event) and the thread is
not marked as needing an operator. A pending hold flags exactly as above
once `$FORK_SANDBOX_POSTMASTER_GRANT_PENDING_TIMEOUT` seconds (default
7200, two hours: long enough for a slow preview deploy, on the order of an
hour, plus one re-run of it, short enough that a grant that is never
coming is flagged the same working session; `0` turns the quiet hold off)
have passed since the root arrived (the root message file's write time) —
on the next `deliver` pass, whether or not a new message arrives. A value
that is set but not a non-negative integer fails `deliver` at startup. The
held seat is released by a grant exactly as below. Unless
the thread's root carries `X-Grant: none` (`mail send --no-grant`): that
thread has no environment to wait for, so the seat spawns at once with no
`--allow-namespace`, `--reach-probe`, `--host-alias`, `--agent-resources`,
`--context-ro` or `--context-secret` flags. A thread without that header always holds. Run
`fork-sandbox-mail.sh grant <thread-id> ...` (above) to release it — the
next `deliver` pass picks the grant up and dispatches the held trigger,
and clears that seat's `no-grant` flag reason(s) the way a recovering wake
clears a `wake-exit` one: a journal `clear` line (`<reason> cleared by run
<id>`, the released run's id, or `grant` when the release spawned none), a
`flag-clear` event with `reason=no-grant`, and the flag file replaced by
the newest reason still standing (another seat's flag, a budget flag) or
removed when none is. Nothing but the released seat's `no-grant` reasons
is cleared. See
"The held state file is a read contract" below for the on-disk record, and
`status`'s `held:` section for what's currently waiting.

`$FORK_SANDBOX_POSTMASTER_K8S_TIMEOUT` sets the `--timeout` seconds a k8s
wake gets (default 14400 = 4h); a value that is set but not a positive
integer fails `deliver` at startup, the same posture as
`$FORK_SANDBOX_POSTMASTER_RETRY_BACKOFF`.

A k8s wake that fails leaves its cluster objects in place as evidence. The
postmaster removes them (`fork-sandbox-k8s.sh rm --branch`) once the run
has been harvested for `$FORK_SANDBOX_POSTMASTER_K8S_RETENTION` seconds
(default 259200 = 3 days; `0` keeps them forever), checking at most every
`$FORK_SANDBOX_POSTMASTER_K8S_RETENTION_EVERY` seconds (default 600). It
never removes a Job that `wait --probe` reports as still running, nor
anything from a run it did not launch itself. Each removal emits a
`k8s-reaped` event.

A k8s seat the postmaster declares dead (no `summary.json` and its wrapper
gone, then the probe says the pod failed or is gone, its adoptions are used
up, the adoption could not be launched, or its run directory vanished) is
not left for retention: nothing will ever harvest it again, and its Job
may still be running, or its claude proxy and token Secret may still be
live. The next pass runs `fork-sandbox-k8s.sh rm --branch` for it at once,
emitting `k8s-dead-reaped`. A failed removal emits `k8s-dead-reap-failed`
with the run id and is retried every pass until it succeeds; it never holds
up the harvest. Only cluster objects are removed. The run directory, its
logs and any fetched branch stay as evidence. A run that is still
adoptable, being adopted, or waiting on an unreachable cluster is never
touched. Under `--cluster`, where the mail API container can write run
records, a run is only removed when its run directory is a wake directory
this postmaster made and was spawned with that same branch; anything else
(a vanished run directory included) emits `k8s-dead-reap-refused` and is
left to retention, which probes before it removes.

`$FORK_SANDBOX_POSTMASTER_K8S_DETACH=inline` runs the wake wrapper
synchronously instead of inside its own detached tmux session — a test
seam, not an operator setting.

## A thread's services-hook environment

A project's services hook (docs/sandbox-services.md) may need settings that
differ by thread: a panel that tests against a restored fixture needs the
fixture's name, while a thread that only writes prose needs no fixture at
all. `mail send --services-env KEY=VALUE` (repeatable) attaches them to the
new thread:

    fork-sandbox mail send --from @kickoff --to @panel --subject ... --body - \
        --services-env FIXTURE_TIER=medium

- **Send only.** `reply` refuses it, and so do `--emit` and so a cross-host
  lane-mail send. The mail API refuses it too: its seats are cluster seats,
  which run no services hook.
- **Checked when sent.** The same allowlist as `fork-sandbox run
  --services-env` applies (`SERVICES_ENV_ALLOW` in
  `~/.config/fork-sandbox/services.env`, plus the names refused outright).
  A refused value writes nothing: no thread, no state file.
- **Stored as thread state.** `.postmaster/services-env/<thread-id>.env`
  holds one `KEY=VALUE` per line, in the order given, written atomically
  before the root message is placed.
- **Forwarded to local seats with services on.** Every wake of a local seat
  on the thread gets each line as `--services-env`, and fork-sandbox.sh checks
  them against the allowlist again. A seat with `services: false` gets none.
  A `backend: k8s` seat gets none either: its pod runs no host-side hook.

## The review target

A review thread (a patch series a panel of seats is reviewing) needs one
shared answer to "which commit are we reviewing now": a branch, a sha,
and a version number. Without it, each seat tracks its own lineage and
the panel can silently review different commits. The review target is
that shared answer, and it moves in exactly two ways: a kickoff sets it
when the thread opens, and the author seat moves it when it posts a new
version.

Two `review-target` fleet keys assign the roles (see the table above;
either backend may carry them):

- `sets` — the author seat. At most one per fleet. Its harvested reply
  moves the target by carrying a `Version: <n>` header.
- `follow` — a reviewer seat. It spawns checked out at the thread's
  target sha instead of its own lineage branch.

### Setting it: `mail send --review-target <branch>:<sha>`

A kickoff (CI or an operator) opens a review thread with:

```
fork-sandbox-mail.sh send --review-target <branch>:<sha> ...
```

The value splits on the **last** `:` — a branch name cannot itself
contain `:` (`git check-ref-format`), so the split is unambiguous. Both
halves are validated before anything is written: the branch must pass
`git check-ref-format --branch` and contain no whitespace; the sha must
match `^[0-9a-f]{40}$` or `^[0-9a-f]{64}$`. Mail itself never resolves
refs or runs git against a project — it also runs inside the mail API's
container, which is deliberately confined to the mail root — so the
postmaster is what checks the sha against the project repo, at spawn
time (below). `reply` refuses `--review-target` outright: a target moves
only through the `sets` seat's `Version:` header, never through an
arbitrary reply.

A valid `send --review-target` writes the thread's state file (see
below) with `VERSION=1`, then stamps the message with
`X-Review-Target-Set: <branch> <sha>`, `X-Review-Target: <branch> <sha>`
(the same value — every message about a commit carries `X-Review-Target`,
and the setter also carries `X-Review-Target-Set` on top of it), and
`X-Version: 1`. A later failure (attachment staging, placement) removes
the state file again, the same rollback a k8s grant gets.

### The state file

`$MAIL_ROOT/.postmaster/review-target/<thread-id>.env`, `KEY=value`
lines, written atomically (a temp file in the same directory, then
renamed into place, so a reader never sees a partial write):

```
BRANCH=<branch>
SHA=<40- or 64-character lowercase hex>
VERSION=<positive integer>
SET_BY=@<name>
SET_AT=<UTC ISO-8601>
```

Its absence means the thread has no review target — every seat still
reviews its own lineage, exactly as before this feature existed.

### Spawning a `follow` seat at the target

When a `follow` seat wakes on a thread that has a state file, the
postmaster passes `--checkout <sha>` instead of the seat's own lineage
checkout. `--services-trust-ref` is unchanged: it stays the repo's HEAD,
never the target, because the author's service definitions are not
trusted just because they are under review. If the sha is not yet in the
project repo, the postmaster fetches `refs/heads/<branch>` from `origin`
(when one is configured) and checks again; still missing, the thread is
flagged (keyword `review-target`) and the triggering message stays
pending rather than spawn a seat with nothing to check out. A `follow`
seat on a thread with no state file, and a `sets` seat always, keep the
ordinary lineage path.

A local seat keeps a persistent clone, so it moves only when the target
is new to it. That happens on its first wake, when the target moves to a
new sha, or when its workspace is gone. In those cases the clone gets the
same `--checkout <sha>` and `--services-trust-ref`. On any other wake the
clone continues its own lineage, which already starts at the target, so
commits the seat made between versions survive. A k8s seat has no clone
to continue, so it checks out the target on every wake. A local `sets`
seat is not yet handed the upstream head (`upstream-head-local-seat`
event).

### Moving it: the `sets` seat's `Version:` header

The `sets` seat moves the target by writing a `Version: <n>` header in
its reply file (a positive integer, no leading zero). At harvest:

- `Version:` from any other seat is flagged as malformed — a reviewer
  must never be able to repoint what the whole panel reviews.
- `Version: <n>` that does not strictly advance the current `VERSION` is
  flagged and not posted; the state file is unchanged.
- Otherwise the post is stamped `X-Review-Target-Set: <branch> <sha>`,
  `X-Review-Target: <branch> <sha>` (the same value), and `X-Version: <n>`
  (the sha is resolved from the branch this wake itself committed to),
  and the state file is rewritten **only after the post succeeds** — a
  failed post must never move a target that nothing on the thread
  announced.

A harvested reply from the `sets` seat that carries no `Version:` while a
target exists is stamped `X-Version: <current VERSION>` and nothing else
changes. See "The header contract" above for the full meaning of all
three headers.

### Upstream moved: `mail reply --upstream-head <branch>:<sha>`

A PR under panel review can be pushed to by its human author. The `sets`
seat (the author persona) then has to post that push as the next
version, but a seat pod receives exactly one ref — its own wake branch.
`reply --upstream-head` tells a running review thread that the upstream
moved:

```
fork-sandbox-mail.sh reply --from @ci-demo --reply-to <message-id> \
    --to @pr-author --upstream-head feature/x:<40-hex sha> --body ...
```

`<branch>` must pass `git check-ref-format --branch` (no whitespace);
`<sha>` must be a full 40-hex lowercase commit sha — anything else is
refused. The reply is stamped `X-Upstream-Head: <branch> <sha>`. It is
reply-only: `send --upstream-head` is refused, since there is no thread
to move. It is the only way to produce the header — a raw `--header
X-Upstream-Head: ...` is refused by `mail` and by the mail API (for an
operator token too). Over the mail API the flag needs the `upstream` cap
(operator tokens have every cap); see [docs/mail-api.md](mail-api.md).

The message is ordinary mail: address it to the `sets` seat and it wakes
that seat through the normal path. Additionally, when the postmaster
routes a message carrying `X-Upstream-Head` **from a sender that is not a
fleet agent** (a fleet seat's copy is ignored and logged as
`upstream-head-ignored`; so is a malformed value):

1. **Record.** It writes `$MAIL_ROOT/.postmaster/upstream-head/<thread-id>.env`
   — `BRANCH`, `SHA`, `MSGID` (the announcing message), `SET_AT` —
   atomically and wholesale. The newest announcement wins.
2. **Reset.** Like operator mail (rule 1), it clears the thread's
   needs-operator flag and resets its spawn budget. `seq/<thread-id>` is
   never reset. (In a cluster this applies to any non-fleet sender, not
   only one on the operator list: the `upstream` cap at the API is what
   authorized the message.)
3. **Fetch, defer, or flag.** Before waking the thread's `sets` seat, if
   the file exists, it makes sure the sha is in the project repo: it fetches
   `refs/heads/<branch>` from `origin` (when configured), then requires the
   sha. A miss — the ref is not on `origin` yet, the fetch fails, or the
   fetch works and the sha is still absent — does **not** flag at once,
   because `origin` is often a forge pull mirror that syncs every few
   minutes and the announcement beats it. The wake is held in
   `fetch-wait/<thread-id>/<agent>` and re-checked on later passes (after
   15 s, 30 s, then every 60 s; nothing sleeps, so other threads keep
   routing) until `$FORK_SANDBOX_POSTMASTER_FETCH_WINDOW` seconds (default
   `300`) have passed since the first miss. A re-check that finds the sha
   wakes the seat as if the first fetch had worked (step 4). A window that
   runs out flags the thread (keyword `upstream-head`) and the seat is
   **not** woken — the branch really moved on again. A newer announcement on
   the thread supersedes a pending wait and its window starts fresh; the
   wait is on disk, so a restarted postmaster resumes it. `0` restores the
   flag-at-once behavior, as does a project with no `origin` (nothing to
   wait for). The same wait covers the review-target sha a `follow` seat is
   checked out at (keyword `review-target`). Events:
   `defer ... reason=fetch-miss attempt=<n>` per failed check, and
   `defer-resolved ... reason=fetch-miss attempts=<n>` when it resolves; a
   thread with a pending wait is not quiescent.
4. **Deliver.** The seat's k8s launch gets `--extra-ref upstream=<sha>`, on
   **every** wake of that seat while the file exists. The postmaster keeps
   no "answered" state; the persona decides whether it has already
   answered the push. The seat's `--checkout` is unchanged (its lineage,
   or the review target before it has one) — `upstream` is an additional
   ref, not a checkout. No other seat, `follow` included, gets the
   `upstream` ref (every k8s seat does get the thread's prior heads, a
   separate mechanism: "Prior heads in a seat's clone" below).

In the pod the commit is a **local branch named `upstream`**, created
right after the clone from `origin/upstream`; the wake branch stays checked
out, and the end-of-leg fetch-back is unchanged (only the wake branch comes
home). The persona may reset its wake branch to `upstream` and post
`Version:`: nothing on the review-target path checks ancestry, so a target
that is not a descendant of the previous one (the human rebased or
squashed) is accepted and recorded as is.

One case needs no commit: the human pushed the current target's own tip
unchanged, so the seat's `git reset --hard upstream` is a no-op and its
empty wake branch is deleted. When a `sets` seat's `Version:` reply finds
no wake branch **and** the thread's upstream-head file records exactly the
current review target's sha, the reply is accepted instead of flagged
"did not come back": it is stamped with the CURRENT target's branch and sha
(`X-Review-Target-Set`/`X-Review-Target`) and the new `X-Version`, and the
review-target file keeps its sha and takes the new `VERSION`. Any other
missing branch (no upstream-head file, or a different sha) is flagged as
before.

The seat sees the announcement in its thread view: `mail-render --text`
prints an `Upstream-Head: <branch> <sha>` line right after `Hops:` for a
message carrying `X-Upstream-Head`. Like every header line it is
unquoted, while a body line reading `Upstream-Head: ...` renders
`> `-quoted, so a body cannot forge one. The other `X-*` headers follow
it under their real names (see `--text` under the renderer below).

Local (non-k8s) seats get no `upstream` branch: the postmaster only logs an
`upstream-head-local-seat` event when a local `sets` seat wakes on a
thread with an upstream-head file.

### Prior heads in a seat's clone

On a thread's later versions every seat must be able to
`git range-diff old...new` without fetching, so **every `backend: k8s` seat
gets, on every wake, one extra local branch per prior head of the thread**
(the same `--extra-ref NAME=SHA` mechanism as `upstream`, which is kept
exactly as above and comes first). Two families, both read from the
thread's own messages — the archive is the record, there is no state file:

- `review-v<N>`: the review target's sha at `X-Version` N, for every N
  below the current `VERSION`. Source: the messages stamped
  `X-Review-Target-Set` and `X-Version`; the current version's sha is the
  seat's own checkout (or `upstream`), so there is no `review-v<current>`.
- `head-<id>`: one per `X-Upstream-Head` message from a non-fleet sender
  (the messages the postmaster acts on under "Upstream moved"), the latest
  included. `<id>` is the first 12 hex digits of the announcing
  Message-ID with its hyphens removed. These are not numbered: a consumer
  maps announcing messages to its own version numbers.

Names match `^[a-z][a-z0-9-]{0,30}$` and are unique within a wake. A thread
with no review target and no upstream-head messages gets no new flags at
all, and local (non-k8s) seats are unchanged.

Each sha is **pinned** in the project repo under
`refs/fork-sandbox/review/<thread-id>/<name>` the first time the postmaster
sees it there (created once, never moved), so a force-push upstream and a
gc cannot lose it. When an upstream-head announcement is recorded the
postmaster fetches the announced branch from `origin` if the project repo
lacks the sha, and pins the `head-<id>` ref at once, so a force-push before
any seat wakes (or a carry that wakes nobody) loses nothing. A sha the
project repo still does not hold is skipped at wake time with a
`review-history-missing thread=<8> ref=<name>` event; the wake goes ahead
without that ref and nothing is flagged. No fetch is attempted at wake time.

### Upstream closed: `mail reply --upstream-state closed|open`

When the pull request a panel reviews is merged or closed, whatever runs
the seats' environment is torn down, and a wake into it fails. The
postmaster is the only party that can stop spawning them, so the system
that closes the PR tells it:

```
fork-sandbox-mail.sh reply --from @ci-demo --reply-to <message-id> \
    --to @pr-author --upstream-state closed --body ...
```

The value must be `closed` or `open`. The reply is stamped
`X-Upstream-State: <value>`. It is reply-only (`send --upstream-state` is
refused), may be combined with `--upstream-head`, and is the only way to
produce the header: a raw `--header X-Upstream-State: ...` is refused by
`mail` and by the mail API, case-insensitively and for an operator token too.
Over the mail API the flag needs the `upstream` cap, exactly like
`--upstream-head` (see [docs/mail-api.md](mail-api.md)).

Only a message **from a sender that is not a fleet agent** (operator or
external/client mail — rule 1's test, but not narrowed to the operator list
under `--cluster`) changes the thread's state. A fleet seat's copy is
delivered normally and logged as `upstream-state-ignored`
(`reason=fleet-sender`; an unknown value is `reason=malformed`): a seat can
neither close nor reopen a thread. The state is persisted in
`.postmaster/upstream-state/<thread-id>.env` (`STATE`, `MSGID`, `AT`) and
survives a postmaster restart. A thread that never saw the header is open.

From the moment the closing message is routed, the thread is **closed**:

- **Nothing spawns.** New-message wakes, follow-up wakes at harvest, retries
  of failed wakes and held-seat releases are all refused, each with a
  `refuse thread=… agent=… reason=upstream-closed` event. No spawn budget is
  spent. (At route time the event names only the message's `To:`
  candidates; Cc resolution and triage are skipped, as for a refused
  message.) The closing message itself wakes no one, whatever its `To:`/`Cc:`
  say. A pending retry or held seat is dropped when it comes due, and neither
  keeps the thread from going quiescent.
- **Nothing is flagged for it.** An existing needs-operator flag is cleared
  when `closed` arrives, journaled like an unflag. A wake that was already
  running is left to finish (the postmaster has no way to stop one). If it
  exits non-zero, its wake-exit record is still written (see "Status") but
  no wake-exit flag is raised and no retry is scheduled; likewise for a wake
  that never produced `summary.json`, whose run dir vanished, or whose k8s
  wait timed out. If it exits 0 and its harvest posts mail, that mail is
  archived and wakes no one.
- **The context bundle goes.** A context bundle the thread holds (see "A
  thread's context bundle" above) is removed, event
  `context-bundle-removed thread=<8>`. Reopening does not bring it back.
- **Mail still delivers.** The archive is unaffected; only wakes stop.

The thread **reopens** on a non-fleet `X-Upstream-State: open`, or on any
non-fleet message that records an `X-Upstream-Head` (a reopened PR that got
a push). Routing is then exactly as before the close: rule 1's reset applies
as it does today. Plain operator mail without either header does **not**
reopen a closed thread; the operator reopens deliberately with
`--upstream-state open`. When one message carries both `--upstream-head`
and `--upstream-state`, the explicit state wins.

A state change emits `upstream-state thread=<8> state=closed|open msg=<8>`;
a redundant `closed` on a closed thread changes nothing and emits nothing.
The thread's state is in `postmaster status --thread <tid> --json` (see
"Status") and in `FS_HOOK_UPSTREAM_STATE` for every hook; the human `status`
view lists closed threads as CLOSED. A closed thread fires `on-quiescent`
once when it goes quiet, as any thread does.

### Status

`postmaster status --thread <tid> --json` includes `grant_mode`: `"none"`
when the root says `X-Grant: none` (even if a grant file exists),
`"file"` when only a grant file exists, `"missing"` otherwise; the boolean
`grant` keeps meaning "a grant file exists". It also includes `budget` (the thread's
effective budget, an integer), `budget_source` (`"thread"` while the root's
`X-Thread-Budget` is in force, `"global"` when it is absent, malformed or
larger than the global and so clamped) and `spawns_total` (every spawn the
thread ever made, from the per-thread `seq/` record, which no reset
touches — unlike `spawns`, which operator mail and upstream-head messages
reset). It also includes a `review_target`
field: an object with `branch`, `sha`, `version`, `set_by`, `set_at`, or
`null` when the thread has no review target.

`runs` lists every run of the thread, one object each:

| Key | Meaning |
|---|---|
| `run_id` | the run's id |
| `agent` | the seat |
| `state` | `live` or `harvested` |
| `run_dir` | the run directory (a k8s seat's wake dir) |
| `resumed` | the session id the wake resumed, or `null` |
| `trigger` | message id the wake was for; `null` on a record that predates the key |
| `review_target_sha` | the thread's review-target sha when the wake spawned, for every seat whenever the thread has a target; `null` otherwise |
| `review_target_version` | the same target's version (an integer), same rule |
| `spawned_at` | ISO-8601 UTC time the run record was written (for a k8s seat, the Job's submission, not the container's start; for a handler seat, after its handler ran); `null` on a record that predates the key |
| `harvested_at` | ISO-8601 UTC time the run was harvested; `null` while live |
| `replies` | replies actually posted; `null` while live |
| `reply_files` | reply files found, malformed ones included; `null` while live |
| `outcome` | `clean` or `failed`; `null` while live |
| `retry_of` | the run id this run retried, or `null` |

A run harvested before these keys existed shows `null` for the ones it lacks
(`review_target_sha`/`_version` fall back to the older follow-seat-only
record when it has one); it is never an error. `retries` lists the thread's
retry records as `{"agent", "state", "attempt", "due_s", "reason"}`, where
`reason` is `failed` or `malformed` (see "Silent wakes"). `wake_deferred` is
a list of `{"agent": ..., "message_id": ...}`, one per seat whose wake gate
deferred it and nothing has since woken (rule 5), empty when there is none.

A thread that has ever seen `X-Upstream-State` also has an `upstream_state`
field: `{"state": "open"}`, or, when closed, `{"state": "closed",
"message_id": "<the closing message>", "at": "<UTC timestamp>"}`. The key is
absent on a thread that never did, so its output is unchanged. The plain
(human) `status` ends with an `upstream closed:` section, one
`<thread-id>: CLOSED at <time> (msg <id>)` line per closed thread, printed
only when there is one.

It also includes a `seat_notes` list, always present (`[]` when the thread
has none): one entry per note of an `on-failure: note` seat, oldest first,

```json
{"agent": "<seat>", "reason": "<note keyword>", "at": "<UTC timestamp>",
 "run_id": "<run id>"}
```

where `agent` is the bare seat name (as in `runs[].agent`), `reason` is one
of the keywords listed under the fleet's `on-failure` key, and `run_id`
names the failed run when the failure belongs to one (a harvested wake,
crash-retry exhaustion, a Kubernetes failure streak) and is `null`
otherwise (a spawn, grant, handler or snapshot failure, a discarded
reply). It is what tells an advisory seat that failed from one still at
work; operator mail and `unflag` empty it.

It also includes a `wake_failures` list, present only on a thread where a
wake has exited non-zero (a thread whose wakes all succeeded has no such
key, so its output is unchanged). One entry per failed attempt, oldest
first, each keyed by that attempt's run id so a retry never replaces an
earlier attempt's entry:

```json
{"run_id": "<run id>", "agent": "<seat>", "exit_code": 1,
 "at": "<UTC timestamp>",
 "log": {"state": "captured", "source": "pod-log-agent.log",
         "lines": 40, "truncated": true, "tail": "<text>"},
 "cleared": null}
```

A failed Kubernetes wake may also have `"kubernetes"` with `pod_phase`,
`pod_reason`, `pod_message`, `container_reason`, `container_message`,
`container_exit_code`, and `container_signal` when the cluster reported
them. The numeric `exit_code` above remains the launcher result; a runner
may have container exit 137 while the launcher exits 2. Kubernetes text is
stripped of controls and capped at 512 bytes per field. The needs-operator
flag and human `status` include a concise pod/container reason after the
`(run <id>)` token. If the pod status is unavailable, the ordinary numeric
exit remains visible without an invented cause.

`log.tail` is the end of the failed agent's own log, capped at the last 40
lines and 8 KiB (`truncated` says whether anything was cut). For a k8s seat
the source is the agent container's pod log that the fetch saved under the
run's `evidence/` directory (`pod-log-agent.log`, never a sidecar's); for a
local seat it is the run dir's `sandbox.log`. When there is no tail,
`log.state` says why instead (`missing`: no such file, `empty`: zero bytes,
`unavailable`: the run dir or log could not be read, or the log is a
symlink, which is never followed) and the entry has no `tail`, `lines` or
`truncated`. The tail is untrusted text from a sandboxed agent: ANSI
escapes and other control characters other than newline and tab are
stripped before the caps apply, and it reaches the JSON only as a string.
It never reaches the event stream or the thread's mail. `cleared` is `null`
while the failure still counts toward the thread's flag, or
`{"by": "<run id>|operator", "at": "<UTC timestamp>"}` once it does not; a
cleared entry keeps its tail. The `flag` event for a wake-exit carries
`log=<run id>` to name the entry (see "The event stream"). Non-zero exits
of seats that produced a `summary.json` are covered; a wake that never
produced one is flagged as before and has no entry.

A k8s wake-exit flag reason also ends with the wake's own last words:
`; output: <tail>`, the last 3 non-blank lines of what the launch printed
(the wake dir's `launch.log`, or the detached wrapper's `wake.out` when
that is empty), joined with ` | `, capped at 300 bytes (the end kept), on
one line with ANSI and control characters stripped. A wake that exits
non-zero within a minute — an exhausted model quota, an expired token, a
pod that never started — has no agent log at all, and this is then the
only text that says why. That output can echo anything the launch path
printed (a credential or headroom hook's stderr, a server's error body),
so anything token-shaped is replaced with `[redacted]` before the caps
apply: known token prefixes (`sk-`, `ghp_`, `github_pat_`, `glpat-`,
`xox?-`, `AKIA`, `ya29.`), JWTs, `Bearer`/`Basic` credentials, private-key
headers, the value of any `key=value` or `"key": value` whose key names a
token, secret, password, credential, auth or API key, and any run of 32 or
more token characters mixing letters and digits that is not a plain UUID.
The keyword stays `wake-exit` and the `(run <id>)` token stays where it
was, so the flag clears exactly as below; only the reason text grows. A
wake that printed nothing keeps the old reason.

### A successful retry clears its seat's wake-exit flag

When a later wake of the same seat on the same thread exits 0 (a posted
reply is not required; no reply is a valid outcome), the postmaster clears
the wake-exit reason that seat's earlier failures raised, and nothing else:
another seat's wake-exit, a `failed after N retries` flag, a budget flag or
any other reason stays, and only a thread with nothing left is unflagged.
Because the flag file holds one reason (a later flag overwrites it), what
remains is read from the flag journal. The journal keeps the original
`flag` lines and gains a `clear` line; the failed attempt's `wake_failures`
entry keeps its log tail and gains `cleared`; and a `flag-clear` event
reports it. Exhausted retries are not a wake-exit, so a success never
clears them. An operator's `unflag` (or operator mail) marks open entries
`cleared` by `operator`.

A dead wake's `no-summary` flag (`wake never produced summary.json: <run
id>`) clears the same way. Its reason names only the run, so the seat it
belongs to is read from that run's record (`runs/<run-id>.env`): a clean
wake of the seat clears that seat's no-summary reasons and no other
seat's, with a `clear` line and a `flag-clear` event with
`reason=no-summary`.

The flag file never falls back to a no-summary reason whose seat has had
a clean wake since, even one the journal has no `clear` line for. Before
no-summary flags were cleared, a seat's recovery left no `clear` line, so
the next clear of anything else on the thread (another seat's wake-exit, a
silent-wake reply, a no-grant release) rewrote the flag file to that
still-open no-summary reason, re-flagging a thread whose seats had all
recovered. Journals written then still hold such lines; they are read as
answered.

As a guard, a dead run harvested after a later wake of its seat on the
same thread already exited 0 is not flagged either; its harvest still does
everything else (the outbox, the retry bookkeeping, the dead-seat
teardown), and a `flag-skip` event reports it. Normal operation never gets
there: a run counts as live until it is harvested, and the postmaster
never wakes a seat that has a live run, so this takes a store edited by
hand or by another writer.

## The postmaster

`fork-sandbox postmaster` is the host-side router: it watches the store,
wakes addressed agents by spawning `fork-sandbox run`, harvests their
replies back into the store, and enforces the stop rules.

```bash
fork-sandbox postmaster deliver --project ~/src/proj [--once]
fork-sandbox postmaster status
fork-sandbox postmaster flag   <thread-id> [reason]
fork-sandbox postmaster unflag <thread-id>
```

The postmaster can also run as a cluster Deployment instead of on a
laptop; see [docs/cluster-postmaster.md](cluster-postmaster.md).

Before anything else, `deliver` runs `fleet check` once and refuses to
start at all if it fails (skipped only when there is no fleet file, or no
personas directory, to check) — a fleet.yaml typo in one agent's
`persona`, `harness`/`network` pairing, `preset`, or handler `command`
blocks mail for every agent, not just the broken one, until it is fixed.
The error goes to `deliver`'s own stderr, so a backgrounded postmaster
that hits this reports it there and nowhere else. Right beside that
check, `deliver` also refuses to start if BOTH candidate seat sources are
missing — no fleet file at `$FORK_SANDBOX_FLEET_FILE` (default
`~/.config/fork-sandbox/fleet.yaml`) AND no personas dir at
`$FORK_SANDBOX_PERSONAS_DIR` (default `~/.config/fork-sandbox/personas`)
— since with neither, every message's To:/Cc: expansion resolves no one
and `deliver` would run forever routing every message to nobody, with no
error anywhere to explain why. A fleet using only ONE of the two is a
documented, valid mode (personas-only, or handler-exec-only) and keeps
running, but prints a startup WARNING naming the missing path and which
mode its absence implies — a typo'd env override otherwise looks
identical to a deliberate one-absent setup. Once past those gates,
`deliver` loops — scan, route, harvest, sleep
`$FORK_SANDBOX_POSTMASTER_INTERVAL` seconds (default 15) — until
SIGTERM/SIGINT. `--once` does a single pass and exits. `status` prints
one screen: unrouted count, every live run, every thread flagged
needs-operator with its reason and how many flag events its journal has
recorded (or `(no journal)` for a flag predating the journal, e.g. one set
by an older version of this script before an upgrade — that is unknown
history, never reported as zero), each thread's spawn count. `flag` and
`unflag` set that flag by hand — to silence a thread you intend to leave
alone, or to re-arm one after fixing whatever tripped it. Every `pm_flag`
call appends one line to that thread's needs-operator journal (timestamp,
`flag`, keyword, reason); `pm_unflag` appends an `unflag` line (timestamp,
`unflag`, empty keyword, empty reason) only when the thread was actually
flagged — rule 1's operator reset calls it unconditionally on every
operator/external message, and journaling every one of those no-ops would
drown the real transitions in noise, so a redundant unflag on an
already-clear thread appends nothing. The journal is append-only operator
history and never affects the current reason or routing.

### The event stream

Every route/harvest pass, `deliver` prints one porcelain line per action
worth operator eyes to stdout, unbuffered enough to `tail -F` or pipe
live: `pm <event> thread=<short-id> agent=<name> key=val...`, where
`thread` is the thread id's first 8 characters and `agent` is always the
resolved fleet registry name, never raw header text. The seventeen events are
`spawn` (agent, thread, run, via=to|cc), `harvest` (agent, thread,
replies=<count>, emitted for both LLM and handler seats), `flag` (thread,
reason=<fixed keyword>; the `wake-exit` flag adds `log=<run-id>`, the entry
of `status --thread --json`'s `wake_failures` that holds that attempt's log
tail, and omits it when no entry could be written), `flag-clear` (thread,
agent, reason=wake-exit|no-summary|silent-wake|no-grant, run=<failed run id> (not for
no-grant), by=<recovering run id, or `grant`>,
flagged=yes|no — a seat's successful wake cleared its earlier wake-exit
or no-summary flag, a seat's reply cleared its earlier silent-wake flag, or a grant that
released a held seat cleared its no-grant flag; `flagged` says whether the thread is still flagged for something
else; one line per cleared attempt), `flag-skip` (thread, agent,
reason=no-summary, run=<dead run id>, by=<the seat's later clean run id> —
a dead run was harvested after its seat had already recovered, so the
thread was not flagged for it; a guard that only a hand-edited store
reaches), `retry` (thread, agent, trigger=<short-id>,
attempt=<n> — a deferred retry firing; a discarded-reply retry has
reason=malformed in place of attempt; see "Retrying a dead wake" below),
`regate` (thread, agent, run=<harvested run id> — a deferred seat's wake gate
re-run after that run posted no reply; or thread, agent, source=timer,
attempt=<n> — the timed re-gate's n-th ask of a standing deferral; see
rule 5),
`note` (thread, agent, reason=<keyword> — an `on-failure: note` seat failed
where another seat would have flagged the thread; the keyword is the one the
flag would have carried, or a more specific one where the flag's would be
`other`: `k8s-timeout`, `k8s-failure-streak`, `snapshot-failed`, and
`wake-exit` for a headroom refusal),
`silent` (thread, agent, reason=replied-on-target — an `on-silence` seat's
clean wake posted nothing on a review target it had already replied on, so
the thread was not flagged; see "Silent wakes"),
`skip` (thread, agent, reason=wake-when — a seat's wake gate said nothing
is owed and dropped the seat's deferral; see rule 5),
`defer` (thread, agent, reason=wake-when — a seat's wake gate said not
now; see rule 5; or reason=fetch-miss, attempt=<n> — the sha a wake needs
is not on `origin` yet, so the wake is held and re-checked; see "Upstream
moved" step 3), `defer-resolved` (thread, agent, reason=fetch-miss,
attempts=<n> — the held wake's sha arrived and the wake proceeds; a window
that runs out ends in the ordinary `flag` event), `wake-gate-error` (thread, agent,
reason=exit-<N>|timeout|missing|context — a gate could not answer and
the seat was woken anyway),
`advisory-gate` (thread, agent, rc=<status>|missing|context, floor=<sha|->,
checkout=<sha|-> — a finalize seat's gate ran advisory for an operator's
wake; see rule 5),
`refuse` (agent, thread, reason=hops|budget|budget-reserved|upstream-closed — at
route-pass time this names only the message's `To:` candidates, since a
refused message skips Cc resolution outright, but the same gate is
re-checked at follow-up-wake time against whichever agent owns the live
run a pending message is waiting on, and that agent can be one originally
woken via Cc — so a Cc-woken seat's follow-up can still produce a refuse
line), `upstream-head` (thread, sha=<12 hex> — an upstream-moved announcement was
recorded), `upstream-head-ignored` (thread, reason=fleet-sender|malformed),
`upstream-head-local-seat` (thread, agent — see "Upstream moved" above),
`review-history-missing` (thread, ref=<name> — a prior review head is not
in the project repo and was left out of a k8s wake; see "Prior heads in a
seat's clone"),
`grant-ignored` (thread — a k8s seat woke on a `--no-grant` thread that
has a grant file; the file was not forwarded),
`context-bundle-ignored` (thread, reason=context-secret — a k8s seat woke
on a thread whose bundle sits beside a grant `--context-secret`; only the
Secret was forwarded), `context-bundle-removed` (thread — the thread was
closed and its context bundle removed; see "A thread's context bundle"),
`previous-transcript` (thread, agent, staged=yes|no, reason=missing|oversized|copy
when no — a follow seat's fresh session on a new review target; see "A
new version is a fresh session"),
`upstream-state` (thread, state=closed|open, msg=<8 hex> — the thread's
upstream state changed), `upstream-state-ignored` (thread,
reason=fleet-sender|malformed — see "Upstream closed" above),
`triage-skip` (agent, thread), `handler` (agent,
thread, exit=<status>), `hook` (thread, hook=<event>, file=<basename>,
exit=<n|timeout|lost|launch>; a hook finished or failed to launch; it
has no `agent` field; see "Hooks" below), `route-resume` (thread,
msg=<8 hex>, seats=<n> — a route pass is finishing a message a previous
process left part-woken; see "A message's seats survive a restart"),
`route-paused` (thread, msg=<8 hex>, seats=<n> — SIGTERM/SIGINT stopped
a message's seats mid-way; the next process resumes them), `pass`
(`index=<s> hook-reap=<s> [harvest-first=<s>] route=<s> held=<s> finalize-held=<s>
fetch-wait=<s> retry=<s> harvest=<s> regate-timer=<s> k8s-dead-reap=<s>
k8s-retention=<s> deferral=<s> hook=<s> total=<s>` — one line at the end of
every pass, `--once` included: the seconds each stage took and the whole
pass took, in stage order, to the millisecond (to the whole second under
bash 4, which has no `$EPOCHREALTIME`); it has no `thread` or `agent` field, and a pass
SIGTERM/SIGINT cut short names only the stages that ran; `harvest-first`
appears on the first pass of a long-lived `deliver` loop only, never
`--once`: that pass runs harvest once more ahead of route, so wakes the
previous process handed off are adopted, and finished ones harvested,
before a restart's backlog is routed), `route-msg` (thread,
msg=<8 hex>, secs=<s>, outcome=<word>[,<word>...], seats=<n>, then
`<step>=<s>` for each step the message went through and `other=<s>` —
where one message's route time went: one line per message the route
stage handles past the routed-marker fast path (an already-routed
message emits nothing) whose handling took at least
`FORK_SANDBOX_POSTMASTER_ROUTE_TIMING_MIN` seconds (default 1, decimals
allowed, 0 for every one). `outcome` lists, once each and in the order
they happened, what this pass did with the message's seats: `spawned`,
`pended` (onto a live run), `deferred`, `held` (a grant or finalize
hold), `skipped`, `refused`, `handled` (a handler seat ran), `flagged`,
`paused`, or `debounced` (its thread is not quiet yet; it routes on a
later pass); `routed` when none of these happened. The steps, in the
order first reached, are `headers`, `debounce`, `sender` (the From:
lookup and rule 1), `upstream`, `expand` (To: expansion), `closed`,
`budget`, `cc` and `triage`, `plan` (the route plan and routed marker),
`flag`, and per seat `seat-plan`, `reserve`, `live-check`, `pend`,
`resolve` (`fleet resolve`), `gate-context` (the wake gate's thread
export and status), `gate-hook` (the gate itself), `gate-verdict`,
`handler`, `admission` (review target, upstream head, fetch-wait and
grant holds), `snapshot`, `seq`, `via`, `transcript`, `handoff`,
`prep-session`, `prep-checkout` and `prep-history` (a k8s seat's
session arguments, checkout, and prior review heads), `launch-prep`,
`launch`, `record` and `on-spawn`. A step a message's
seats each went through is one field, summed; `other` is whatever no
step claimed. Seconds to the millisecond, as in `pass`; a message a
`route-resume` finishes is timed the same way, its plan bookkeeping as
`resume`), and `route-dead`
(thread, unresolved=<count> — one
or more `To:` names in rule 0's expansion were @-shaped but did not
resolve as a fleet agent, so the thread is also separately flag'd with
reason `unresolvable To: <names> at <message-id>` (keyword
`unresolvable-to`), unless a hops/budget gate flags the same message
first, in which case that reason wins instead — pm_flag overwrites, not
appends, so only one reason survives a message that trips both; the
names themselves never appear on this line, only the count — `@operator`
does not count here, since `fleet expand` resolves it successfully via
its zero-candidate sink rather than failing (see rule 0 below), and
neither does a name that is the `From` of a message already in the
thread (an external participant, see rule 0). Because
`mail reply` defaults to reply-all and copies a
message's own From/To/Cc into every reply, the same unresolved name tends
to reappear on every later message in the thread; `unresolved` counts
only names not already recorded for this thread (recorded as soon as
`fleet expand` fails to resolve them, whether or not that same message's
flag call actually won — a name first seen on a message that also trips
the hops/budget gate is recorded without the flag event ever firing for
it, since the gate reason wins instead), so a name triggers this event at
most once per thread until a *different* unresolved name appears — this
also means rule 1's operator reset is not immediately undone by an
operator's own reply-all reintroducing a name already recorded before).
This record is shared between `To:` and `Cc:`, not kept separately per
header: reply-all folds a parent's `Cc` into the reply's own `To:`, so a
name already recorded via `Cc` must still read as already-known when it
reappears via `To` on the very next message, or that fold would undo
rule 1's reset in the same pass that performed it.
`flag` goes through this same event-emitting
code, gated the same way — it only prints one when reached via
`deliver`'s own route/harvest pass, so running `flag` directly prints
nothing. `unflag` prints nothing ever, in or out of `deliver`: it has no
event of its own in the seventeen above, so a thread being flagged and later
auto-cleared (rule 1, operator mail) is invisible on this stream — only
the flag is observable, not its clearing. The one exception is a wake-exit
or no-summary flag cleared by its seat's own successful wake (or another
per-seat flag cleared the same way), which has `flag-clear`. This is a stable contract, not
a log file — stderr is unchanged (errors only), and nothing
sender-controlled (Subject, body, raw From, attachment names) ever
becomes a field value on one of these lines.

### Hooks

The postmaster knows harvests, not rounds: a round is a peer's protocol.
It emits four generic events and runs site-supplied executables on them,
so a site can deploy a preview, publish a bundle, or decide a review round
has ended, without the postmaster knowing why.

| Event | Fires |
|---|---|
| `on-spawn` | once for every run record written: a new message's wake, a pending message's follow-up, a retry, a held seat's release, and a handler seat's run |
| `on-harvest` | after a harvest of one run posted at least one message |
| `on-target` | when a thread's review target is set or moves: the kickoff's `send --review-target` is version 1, and a `review-target: sets` seat's `Version:` reply moves it (see "The review target") |
| `on-quiescent` | once per quiescence of a thread, and once more when a quiet thread's flag state changes |

A hook is an executable in `$FORK_SANDBOX_HOOKS_DIR` (default
`~/.config/fork-sandbox/hooks`; the handlers dir,
`$FORK_SANDBOX_HANDLERS_DIR`, has the same shape). For an event, discovery
runs the executable named exactly `on-<event>` AND every executable named
`on-<event>.<anything>`, in lexical order of file name. Each file fires
independently, with its own record, timeout and event line. The dir is
flat files only, never an `on-<event>.d/` directory: the cluster ships it
as a ConfigMap, which cannot hold subdirectories. A missing or
non-executable file means no hook: nothing runs and no event line is
printed. This works the same on a laptop postmaster and a
cluster one; see [docs/cluster-postmaster.md](cluster-postmaster.md) for
how the cluster one gets its hooks.

For auxiliary Kubernetes Jobs launched from hooks, one generic launcher
reads a registry instead of a hook per task; see [docs/aux-jobs.md](aux-jobs.md).

#### The environment a hook gets

A hook inherits the postmaster's own environment, plus:

| Variable | Set when | Value |
|---|---|---|
| `FS_HOOK_EVENT` | always | `on-spawn`, `on-harvest`, `on-target` or `on-quiescent` |
| `FS_HOOK_THREAD` | always | the full thread id |
| `FS_HOOK_MAIL_ROOT` | always | the mail root |
| `FS_HOOK_REPO` | always | the `deliver --project` repo path |
| `FS_HOOK_UPSTREAM_STATE` | always (and the wake gate) | `open` or `closed`: the thread's upstream state — see "Upstream closed" |
| `FS_TARGET_BRANCH`, `FS_TARGET_SHA`, `FS_TARGET_VERSION`, `FS_TARGET_SET_BY`, `FS_TARGET_SET_AT` | the thread has a review target, on every event | the fields of the thread's review target |
| `FS_TARGET_REPO` | the thread has a review target, on every event | same value as `FS_HOOK_REPO` |
| `FS_HOOK_MESSAGES` | `on-harvest` | ids of the messages that run's harvest posted, space-separated, in posting order |
| `FS_HOOK_RUN` | `on-spawn`, `on-harvest` | the run id |
| `FS_HOOK_BRANCH` | `on-harvest` | the wake's branch; empty for a handler seat |
| `FS_HOOK_AGENT` | `on-spawn`, `on-harvest`, and the wake gate | the resolved fleet name |
| `FS_HOOK_MESSAGE` | `on-spawn` | the run's trigger message id |
| `FS_HOOK_VIA` | `on-spawn` | `to` or `cc`, exactly as the run record's `VIA` |
| `FS_HOOK_RETRY_OF` | `on-spawn` | the run record's `RETRY_OF` (the run this one retries); empty when it has none |
| `FS_TARGET_SHA_PRESENT` | `on-target` | `1` or `0`: whether the sha is present in the repo. The postmaster first tries to fetch `origin` for it, and fires either way |
| `FS_HOOK_MESSAGE_COUNT` | `on-quiescent` | the thread's message count |
| `FS_HOOK_FLAGGED` | `on-quiescent` | `1` or `0` |
| `FS_HOOK_FLAG_REASON` | `on-quiescent` | the needs-operator flag file's content; empty when not flagged |
| `FS_HOOK_SECRET_DIR` | cluster only, when `K8S_POSTMASTER_HOOKS_SECRET` is set | `/etc/fork-sandbox/hook-secret` (the postmaster's environment passes through to hooks) |

`on-spawn` fires once per run record, right after the record is written
and indexed, so a hook that reads `status --thread <tid> --json` already
sees the run in `runs[]`, with its `spawned_at`. For a k8s seat that is
the Job's submission, not the container's start. A handler seat's run is
recorded only once its handler has finished, so its `on-spawn` comes then,
just before its `on-harvest`.

`on-harvest` fires once per run, after everything else that run's harvest
does, including the review-target write, so the target variables a hook
sees are the moved ones. A harvest that posted nothing fires no hook.

#### How a hook runs

A hook is detached: launched with `setsid`, stdin `/dev/null`, stdout and
stderr to a log file. It never blocks routing or harvest. It is wrapped in
`timeout`: after `$FORK_SANDBOX_HOOK_TIMEOUT` seconds (default 300) it gets
SIGTERM, and SIGKILL 10 seconds after that. It closes the store lock fd, so
a running hook never blocks the next `deliver`. Nothing retries a failed
hook. (`FORK_SANDBOX_POSTMASTER_HOOK_DETACH=inline` runs hooks in the
foreground; it is a test seam, not for real use.)

Each launch (one per hook file) gets a record directory,
`hooks/run/<id>/`, where `<id>` is
`<epoch>-<event>-<short8>-<random>`. It holds `event`, `thread`, `file` (the hook's basename), the
wrapper's pid with its pid-namespace and boot identity, `log`, and, once
the hook finishes, `exit` (the timeout-wrapped exit status). At the start
of every pass the postmaster reaps records: it emits the event line, moves
the log to `hooks/logs/<id>.log`, and deletes the record directory. A
record with no `exit` whose process is gone is reaped as `exit=lost`.
`hooks/logs/` keeps the newest 100 files. A hook that did not exit 0
(any `exit=` other than `0`) also has its log linked into
`hooks/logs/failed/`, which keeps its own newest 200, so a failure's
output outlives the main set's rotation. Both live under the router
state tree (see "Router state").

The event line is `pm hook thread=<short8> hook=<event> file=<basename>
exit=<n|timeout|lost|launch>`, one per hook file. `timeout` means the wrapped status was 124
or 137. `launch` means the launch itself failed; that one is emitted at
fire time, not at reap time.

#### At most once, and seeding

`on-spawn` fires from the spawn itself and keeps no marker: a fire that a
crash loses stays lost, and nothing replays it. `on-harvest` fires from the
harvest itself. `on-target` and `on-quiescent`
are detected by a pass that runs after the harvest pass, in both `--once`
and the loop. That pass compares the store with markers under
`hook-marks/`: `target/<thread-id>` holds `<VERSION> <SHA>`, and
`quiescent/<thread-id>` holds the thread's message count and whether it
was flagged (`<count> <1|0>`). A marker is
written BEFORE its hook fires, so a crash loses at most one event and never
repeats one.

Markers are kept whether or not a hook exists, so installing a hook later
never replays history. When `hook-marks/` does not exist, the first pass
seeds it (a marker for every thread with a target, and for every thread
quiescent right now) without firing anything. Upgrading a postmaster with
a long store therefore fires nothing for old threads. A thread still busy
at seeding fires when it goes quiet.

#### Quiescence

A thread is quiescent when ALL of these hold:

- no live run for it: no `runs/*.env` with `THREAD=<thread-id>` that lacks
  a `harvested/<run-id>`;
- no unrouted message. This covers debounce, since a message the debounce
  gate holds is unrouted;
- no pending retry under `retries/<thread-id>/` (a record with
  `STATE=pending`; `recovered`, `exhausted` and `FAILS`-only records are
  history and do not count);
- no held seat under `held/<thread-id>/`;
- no wake waiting on a fetch miss under `fetch-wait/<thread-id>/`.

A flagged thread can be quiescent: `FS_HOOK_FLAGGED` is `1`. "The round
ended because someone must act" is still a round ending, and the hook
decides what to do with it.

`on-quiescent` fires once per quiescence: when the message count differs
from the marker and the thread is quiescent. Messages are append-only, so
new activity raises the count, and the hook fires again after the next
message cycle settles.

It also fires once when only the thread's flag state changed: a quiescent
thread that is now flagged where the last fire saw it unflagged, or the
other way round, whatever changed it (an operator's `unflag` or `flag`, a
seat's clean wake clearing its flag, a pass raising one). A hook that
publishes `FS_HOOK_FLAGGED` never keeps a stale value. A new reason on a
thread that stays flagged does not refire. A marker written before the
flag state was kept holds the count alone; the first pass that finds it
on a quiescent thread works out the flag state its fire saw from the flag
journal (the last `flag` or `unflag` line stamped at or before the
marker's mtime), fires once if that differs from now, and rewrites the
marker either way. When the journal cannot tell (no such line, or one in
the marker's own second), the marker is taken to match the current state
and nothing fires.

Quiescent means nothing is running on the thread, NOT that its
participants agreed. A thread where every seat went quiet without a
verdict is quiescent too. A hook that decides a review converged needs a
positive per-seat signal from the messages themselves, not the absence of
objections.

#### Re-firing by hand

For an operator recovering from a failed deploy:

```bash
fork-sandbox-postmaster.sh hook fire --thread <tid> --event on-target|on-quiescent
```

It builds the same environment as an automatic fire: the current review
target and, for `on-quiescent`, the current message count, flag state and
flag reason. It ignores the markers and does not touch them. It runs every
matching hook file in the FOREGROUND under the same timeout, prints one
line per file (`file=<basename> exit=<n>`), and exits non-zero if any hook
failed. It takes no store lock and writes no hook record. `on-harvest` and
`on-spawn` are refused, because they need a run's context. In the cluster postmaster's
container it works from any shell (`kubectl exec`): when `GIT_SSH_COMMAND`
is unset and the deploy key and `known_hosts` that pod-init installs are in
`$HOME/.ssh`, it sets `GIT_SSH_COMMAND` exactly as pod-init sets it for
`deliver` (one shared helper, `fork-sandbox-git-ssh-lib.sh`), so a hook's
`git fetch` passes host-key verification. A set `GIT_SSH_COMMAND` is left
alone.

`FS_HOOK_REPO` and `FS_TARGET_REPO` come from `--project <path>` when given,
else from the project of the last `deliver` (recorded in `$STATE/project`).

### Routing rules

Applied in order to each unrouted message M in thread T. A message is
routed exactly once, and the decision is made before any wake is spawned
for it.

Before rule 0 is ever evaluated, a debounce gate checks whether T is
quiescent: M is routable only when the newest message on T is at least
`$FORK_SANDBOX_POSTMASTER_DEBOUNCE` seconds old (default 30, `0`
disables). A cover plus its patch replies, or a harvested multi-message
reply burst, land as separate non-atomic store writes seconds apart;
without this gate a scan can route the cover before the rest of its
burst has landed, waking a seat to review a truncated thread. A message
that fails the gate is skipped with no side effect — not marked routed,
no flag changed — so the next pass retries it for free. This is a
debounce, not a lock: it shrinks the window from "any scan during the
posting gap" to the gap between the check and the spawn, it does not
close it. One consequence for `--once`: a single `--once` pass over
freshly posted mail defers it, and a later invocation run at least
`$FORK_SANDBOX_POSTMASTER_DEBOUNCE` seconds after the last post on that
thread routes it.

0. **Expand M's `To`**, one address at a time, so an unknown address
   elsewhere in the same `To` cannot fail the whole batch. Every expanded
   name that resolves as a fleet agent is a wake candidate. M's `Cc` is
   expanded the same way; a Cc-expanded name is a candidate too, unless
   that agent's `wake-on-cc` resolves false or, when a top-level
   `triage:` block is configured and M is not operator/external mail,
   the classifier gate described in "The Cc triage gate" below decides
   skip. A name that does not resolve as a wake candidate on either
   header: an unknown fleet name (a typo'd seat or a missing fleet file)
   also flags T needs-operator the first time this thread sees it (see
   `route-dead` above), while an address that is not `@`-shaped at all is
   treated as genuinely external and never flags. `@operator` never
   flags either, but for a different reason: `fleet expand` resolves it
   successfully with zero candidates, so it is simply never a wake
   candidate and never reaches the unresolved path at all.
   An `@`-shaped name that does not resolve but is the `From` of any
   message already in T when M is routed never flags either, on `To` or
   `Cc`: it is an external participant — say a mail-API client that
   opened the thread with `--from @some-client`, which a seat's reply-all
   then names in its `To:` — and a typo'd seat name cannot have sent
   mail into the thread. It is still never a wake candidate and gains no
   rule-1 authority; a name that never sent mail flags exactly as above.
   An unknown fleet name reached via `Cc` flags too, the same way and the
   same once-per-thread dedup, but with its own reason naming it as
   arriving via `Cc` (keyword `unresolvable-cc`) rather than `To`, so the
   operator can tell a missing *observer* from a missing *addressee*. A
   Cc name that DOES resolve to a real seat but is suppressed —
   `wake-on-cc: false`, or a `triage-skip` verdict — is never flagged;
   only a name that resolves to no seat at all is.
   External senders receive mail only in the archive. M's own `From` is
   never a candidate on either header, even when it reaches the list
   only through a list address: a sender never wakes on its own message.
1. **Operator reset.** If M's `From` does *not* resolve as a fleet agent,
   M is operator or external mail: clear T's needs-operator flag and
   reset T's spawn count to 0 *before* applying rules 2–3 to M. An
   operator re-arms a stalled thread simply by mailing into it. Raising
   hops is separate, and needs `mail send --hops` on a fresh thread — an
   operator's `mail reply` copies the parent's `X-Hops` verbatim like any
   other reply. A message carrying `X-Upstream-Head` from a non-fleet
   sender resets T the same way (see "Upstream moved"). Right after this
   rule, and before any wake is considered, the message's `X-Upstream-State`
   is applied (see "Upstream closed"): when T is closed, M is archived and
   routed, wakes no one, and rules 2–5 are skipped.
2. **Hops gate.** `X-Hops == 0` means no wakes from M. Flag T
   needs-operator, reason `hops exhausted at <message-id>`.
3. **Thread budget.** Spawns so far ≥ the thread's budget means no
   wake. The thread's budget is the lower of the global
   (`$FORK_SANDBOX_THREAD_BUDGET`, default 96) and the `X-Thread-Budget`
   on the thread's root message (`mail send --budget`); a root without
   that header, or with a malformed one, uses the global. The budget is
   read from the root, so the upstream-moved reset (spawns back to 0)
   re-arms the thread at its own budget. Flag T, reason
   `thread budget <n> exhausted` (keyword `budget-exhausted`). This is
   checked once per message, not once per candidate: a message addressing
   four agents with one slot left still spawns all four. v1 does not
   ration within a single message — except inside a reserve band:
   a fleet `budget-reserve:` block (`spawns: N`, `agents: [...]`) makes
   the last N spawns of the budget the reserved seats' alone. While the
   count is in the band (`budget − N ≤ spawns so far < budget`, on the
   thread's own budget) the check
   is per candidate: a message addressing a reserved seat and two others
   spawns only the reserved seat. Each refused candidate gets a `refuse
   ... reason=budget-reserved` event and a line in
   `budget-reserved/<thread-id>`, and the thread is **not** flagged: the
   reserve doing its job is not a failure. Flagging waits for
   quiescence — a thread that goes quiet with a line still standing is
   flagged once per message count (keyword `budget-reserved`, reason
   `thread budget <n>: @a refused at <message-id>[, ...] (last <N> spawns
   reserved for @x, @y) and nothing woke it`). A seat's line goes when
   that seat spawns on the thread, so a reset by operator mail (rule 1)
   that wakes it leaves nothing to flag. At or past the budget the
   exhausted check above applies unchanged, reserved seats included.
   Follow-up wakes, retries included, honor the band the same way.
   A thread whose own budget is no larger than the reserve's `N` has no
   room outside the reserve and never wakes anyone: every To candidate
   gets `refuse ... reason=budget`, and the thread is flagged once
   (keyword `budget-reserve`, reason `thread budget <n> is within the
   fleet's budget-reserve spawns (<N>)`; not re-flagged while that reason
   stands; operator mail clears it and the standing condition raises it
   again on that same message). `deliver`'s startup
   check on the reserve is against the global budget only: the kickoff
   cannot know the fleet.
4. **One wake per (agent, message).** An agent named twice — directly and
   via a list, in `To` and/or `Cc` — wakes once. The run's ledger, and
   the handoff itself, record whether `To` or `Cc` actually produced the
   wake. An agent already running a wake for T does
   not get a second spawn; the new message id is recorded on that run as
   a pending message. On a claude seat, it is also delivered live: a
   banner plus the rendered thread is written straight into the run's own
   inbox, and its inbox hook surfaces it alongside operator addenda (a pi
   or codex seat gets neither — those harnesses have no hook to deliver
   through). At harvest, if that live delivery is confirmed to have
   reached the wake AND the wake itself then finished clean, no
   follow-up wake is spawned for it — the running agent saw it and its
   own outbox is trusted to have answered it. A wake that failed after
   live delivery never finished acting on what it saw, so it is treated
   exactly like an undelivered pending message: rules 2-3 are
   re-checked and a follow-up wake is spawned for the newest pending
   message if they still pass. A pending message the run was **already
   shown** is dropped first: when two messages land in one pass, the
   first spawns the seat and the second pends on that run, but the run's
   thread snapshot (`/thread`) already held it. The spawn lists the
   Message-ID of every message in that snapshot
   (`wake-threads/<run-id>.message-ids`, listed just before the render),
   and a pending message on that list gets a `followup-drop` event
   (thread, agent, msg=<short-id>, run=<run id>, reason=shown) instead of
   a wake; when nothing is left, no follow-up is spawned. Only the list
   counts as proof — never a date comparison — so a run with no list (one
   spawned before the list existed, or whose snapshot failed) follows up
   every pending message as before.
5. **Wake gate.** A seat with `wake-when: <suffix>` has
   `$FORK_SANDBOX_HOOKS_DIR/wake-when.<suffix>` (the same flat dir as the
   hooks below, so the cluster ships it in the same ConfigMap) asked
   before it is *spawned*. It runs after rules 2–4, so a message they
   refused never reaches it.
   - **Where it applies.** One choke point guards every spawn of a gated
     seat: a new message whose wake would spawn, and the follow-up wake
     for a pending message at harvest. Not gated: a retry of a failed
     wake, and a held seat's release (both were already admitted);
     delivery into a seat's already-running wake (rule 4: pending, live
     delivery); and a message whose `From` is an operator (rule 1's
     test). Seats without `wake-when` behave exactly as before.
   - **Advisory run.** An operator's message to a seat with `finalize:`
     still runs its gate, *advisory*: the same hook and inputs plus
     `FS_HOOK_ADVISORY=1`, so the wake gets the finalize floor (and start
     sha) only the gate can name. Without a floor, finalize falls back to
     the base and refuses a series whose fixups belong in earlier
     commits. A gate that honours the variable should skip its decision
     and writes the files it writes for an admitted wake. The postmaster
     reads only the floor and checkout files, **whatever the gate exits**:
     its verdict and size file are ignored (the wake runs the `default`
     row), no `defer`, `skip` or `wake-deferred` record comes of it, and
     the wake goes ahead on every outcome. Each run logs one
     `advisory-gate` event (thread, agent, rc=<status>|missing|context,
     floor=<sha|->, checkout=<sha|->); a run that fails, times out or
     writes nothing leaves the wake with no floor and its usual checkout.
   - **Exit codes.** 0 wakes the seat. 1 *defers* it: no spawn, no budget
     slot, a `defer` event, and the trigger is dropped — the seat's next
     wake renders the whole thread anyway. 3 *skips* it: the seat owes
     nothing on this message — no spawn, no budget slot, no
     `wake-deferred` line, a `skip` event (thread, agent,
     reason=wake-when), and the seat's own `wake-deferred` line on the
     thread, if one stands, is dropped (another seat's is left alone).
     An author deferred mid-round while reviewers answer, whose gate
     returns 3 on the last positive reply, so leaves no old deferral to
     flag the converged thread. The answer is honoured the same way on
     every path that asks the gate: a new message, a follow-up wake, and
     the re-gate below. **Anything else fails open**:
     any other exit code, a timeout, a missing or non-executable hook,
     or a failure to build the gate's context wakes the seat and emits
     `wake-gate-error` with `reason=exit-<N>`, `timeout`, `missing` or
     `context`. A broken gate never silently starves a seat.
   - **How it runs.** Synchronously, so routing waits for the answer:
     under `timeout` for `$FORK_SANDBOX_WAKE_GATE_TIMEOUT` seconds
     (default 30; SIGKILL 10 s after SIGTERM), stdin `/dev/null`, stdout
     and stderr in `hooks/logs/`. The postmaster holds the store lock
     meanwhile, so **a gate must only read the store**. It does not
     inherit the lock fd.
   - **What it gets.** The environment every hook gets (`FS_HOOK_EVENT`
     is `wake-when`, plus `FS_HOOK_THREAD`, `FS_HOOK_MAIL_ROOT`,
     `FS_HOOK_REPO`, `FS_HOOK_UPSTREAM_STATE` and the review-target
     variables), plus
     `FS_HOOK_AGENT` (the seat), `FS_HOOK_MESSAGE` (the trigger's
     message id), `FS_HOOK_MESSAGE_FILE` (absolute path of that message
     in the store, to read its headers without searching),
     `FS_HOOK_EXPORT_FILE` (exactly what `mail export <thread-id> --json`
     prints for the thread) and `FS_HOOK_STATUS_FILE` (exactly what
     `postmaster status --thread <thread-id> --json` prints), the last two
     in a temp dir under the state dir that is removed when the gate
     returns, on every path. A gate is thereby pinned to the view the
     postmaster decides on. Every seat also gets `FS_HOOK_CHECKOUT_FILE`,
     a seat with `pipelines:` `FS_HOOK_PIPELINE_SIZE_FILE`, and one with
     `finalize:` `FS_HOOK_FINALIZE_FLOOR_FILE`, all paths in that same temp
     dir: on exit 0 the gate **may** write one token to each — a full 40-
     or 64-hex commit sha the wake starts from, a size key of the seat's
     table, and one the finalized head must descend from. Anything else (no
     file, empty, malformed, an unknown key, a sha the project repo does not
     have) is today's checkout, the `default` row and no floor; see
     "Composed seats" under "The wake". Seats without the keys get neither
     of the last two variables.
   - **A deferral is remembered.** `wake-deferred/<thread-id>` holds one
     `<agent> <message-id> <due> <attempt>` line per deferred seat (a
     later defer of the same seat replaces its line): `<due>` is when its
     next timed re-gate falls (epoch seconds) and `<attempt>` how many
     timed re-gates have run for it (see "A deferral is re-asked on a
     timer" below). A line of the older `<agent> <message-id>` shape
     reads as due now, attempt 0. A seat's line is removed when it
     actually spawns on the thread, by any path — new message, follow-up,
     retry or operator. A thread that goes quiescent with a line still
     standing is flagged once per message count, reason `wake deferred:
     @a at <message-id>[, @b at <message-id>] and nothing woke it`,
     keyword `wake-deferred`, so a deferred seat nothing ever wakes is
     visible — but not while every standing line still has timed re-gates
     left: the flag waits until at least one line has spent its attempts
     (at once with `FORK_SANDBOX_WAKE_REGATE_ATTEMPTS=0`). Every thread
     with a record is checked, not only those with a review target. If a
     thread has both a `wake-deferred` and a `budget-reserved` record, it
     gets one flag with both reasons joined by `; ` and the keyword
     `wake-deferred,budget-reserved`; a `budget-reserved` record flags at
     quiescence as it always did, so that flag names a deferral whose
     re-gates are still running too.
   - **A deferral is re-asked.** The gate runs when a message arrives, so
     nothing would ask again if the seat the author is waiting on then
     wakes, posts nothing usable and the thread goes quiet. After any run
     on a thread is harvested having posted no reply (`replies` 0 — a
     clean wake with no file, a failed wake, every file discarded), the
     postmaster re-runs the gate of every seat with a `wake-deferred` line
     on that thread, through the ordinary spawn path, with the deferred
     message as the trigger (`FS_HOOK_MESSAGE`). Exit 0 wakes the seat,
     exit 1 records the same deferral again, exit 3 drops it, anything
     else fails open as always. A closed thread is skipped, and hops, budget and reserve apply
     as to any follow-up wake. A `regate` event names the thread, the
     seat and the harvested run. The harvested run's record is written
     first, so the gate (whose `status --thread <tid> --json` takes no
     lock) sees that run as harvested with `replies: 0`. If the gate still
     defers, the line is recorded afresh (attempt 0, see below).
   - **A deferral is re-asked on a timer.** A gate may defer for a reason
     that clears with time (capacity, say) on a thread where nothing will
     be harvested again. Each deliver pass, every `wake-deferred` line
     whose due time has passed and whose attempts are not spent is
     re-gated exactly as above — the same spawn path, trigger, exit codes,
     closed-thread skip and hops/budget/reserve — with a `regate` event
     naming the thread, the seat, `source=timer` and `attempt=<n>`. Before
     the gate runs, the line is rewritten at attempt n, due one interval
     n out, so a refused spawn leaves the line standing (as the harvest
     re-gate does) but still spends that attempt; exit 1 records the same
     values again. Interval n (n = 0, 1, …) is `base * 2^n` seconds: a
     defer from any other path (a new message, a follow-up wake, the
     harvest re-gate) is fresh information, so it writes attempt 0, due
     one base interval out. `$FORK_SANDBOX_WAKE_REGATE_BASE` (default
     300) sets the base and `$FORK_SANDBOX_WAKE_REGATE_ATTEMPTS` (default
     4) the number of timed re-gates, so by default a deferral is
     re-asked about 5, 15, 35 and 75 minutes after it was recorded. A
     value that is not a non-negative integer falls back to the default.
     `ATTEMPTS=0` turns timed re-gates off and the flag fires at
     quiescence, exactly as before. A line whose attempts are spent stays
     on disk, so the flag and `status` keep showing it, and is never
     timed-re-gated again; a later defer on fresh information resets it.
     Each timed re-gate runs the gate inline under the store lock like
     any other, at most once per deferred seat per interval.

Together with "a Cc-only wake replies only when something genuinely
matters, not routinely", those rules are the stop rules. Hops bound the
depth of a conversation, the budget bounds its total spend, and the
operator can reset both.

### The Cc triage gate

A top-level `triage:` block in the fleet file (see above) turns on a
cheap pre-filter for observer-tier wakes: before an otherwise-eligible Cc
candidate spawns, a small classifier reads just the triggering message —
never the rest of the thread, never the candidate's own persona body —
and answers one question, "wake or skip". A skip is recorded in that
thread's `triaged` log (visible in `postmaster status`'s `triaged` count)
and costs no spawn; a wake proceeds exactly as it would with no gate at
all. `To:` wakes are never routed through this — the gate exists only
for the "free to reply, not expected to" tier `wake-on-cc` describes.

The gate fails toward waking, not skipping, at every decision point: no
top-level `triage:` block, operator/external mail, a per-agent
`triage: false` opt-out, a candidate with no `description` configured
anywhere (nothing for the classifier to judge relevance against), an
unresolvable agent, a non-zero classifier exit, a timeout (see
`FORK_SANDBOX_POSTMASTER_TRIAGE_TIMEOUT` below), or any reply other than
the exact word `skip` all wake the candidate. A missed skip
only spends a wake the thread budget already allows for; a missed wake
would silence an agent with no way to notice or recover, which is why
the asymmetry runs this direction.

The classifier's own launch is a second, narrower sandboxed seat — not
the candidate's — resolved from the top-level `triage:` block
(`fleet resolve-triage`), defaulting to the claude harness with tools
denied outright (the run's only job is one word, so it is granted none
of the access a real wake needs to do its work). Its prompt embeds the
triggering message's Subject/From/body all `> `-quoted as sender-
authored and explicitly untrusted, alongside the candidate's name and
`description` as the only trusted framing — the same anti-forgery shape
a real wake's handoff uses, applied to a prompt small enough to run
cheaply on every Cc.

### The wake

The prompt embeds only the message that triggered the wake. Its complete
rendered thread is mounted read-only at `/thread/thread.txt` via
`--thread-dir`; read it when the triggering message lacks needed context.
Replies should quote what they answer so the next trigger-only wake usually
has that context. If making the snapshot directory or publishing its rendered
file fails, the postmaster falls back to the old full-thread prompt and passes
no mount. If the renderer itself is unavailable, it cannot construct either
prompt, so it flags the thread and does not launch a wake. This mount is
load-bearing for patch messages addressed `To: @operator`, which are a
spawn-exempt sink and can never trigger a wake.

A wake is one `fork-sandbox run`, with `--preset <name>` added to the
spawn when the seat has one (see "The registry" above and
docs/presets.md). A seat with **no** `preset:` gets no review loop and no
maintainer loop — deliberate: on a fleet, the fleet is the review,
scrutiny comes from other agents reading the reply on the thread, not
from a second model reading the diff. A seat **with** a `preset:` still
gets that, but its preset's own review/fix/maintainer legs, if any, also
run inside that same `fork-sandbox run`, before the postmaster harvests
the run's outbox — a division of labor, not a replacement: the in-run
pipeline reviews the *diff*, the fleet still reviews the *position* on
the thread, on every seat, preset or not. Only the coding leg writes the
wake's `mail-*.md` reply, before any later leg in the preset's pipeline
runs, so the thread always gets the coding leg's own account, unrevised
— read it as "what I did," not as "what this pipeline landed," since a
later leg can still amend or override what was committed without that
ever reaching the reply. A composed seat (below) differs: its reply
describes what landed.

#### Composed seats

A seat with `pipelines:` runs a whole `--pipeline` spec per wake, the row
chosen by size. The wake-when gate may write a size token to
`FS_HOOK_PIPELINE_SIZE_FILE`; a token matching `^[a-z][a-z0-9-]{0,15}$` that
is a key of the table picks that row, and anything else — no file, empty,
malformed, unknown, no gate on the seat, or a wake that skips the gate (an
operator's message) — picks `default`. A retry, a held seat's release and a
fetch-wait re-dispatch skip the gate, so the size chosen when the wake was
admitted is recorded (`PIPELINE_SIZE` in the run record, `SIZE` in the
`held/` and `fetch-wait/` records) and reused; none recorded means
`default`. Every composed wake logs one event:

```
pipeline thread=<t> agent=<a> size=<chosen key> requested=<raw token or -> spec=<spec> floor=<sha or -> checkout=<sha or ->[ checkout_requested=<raw token>]
```

`checkout_requested` appears only when the gate wrote a non-empty checkout
token that was refused (see the start sha below).

The spawn passes `--pipeline <spec>`, `--wake-reply`, and, when the seat
sets them, `--review-brief <file>` and `--finalize-script <file>` (with
`--finalize-floor <sha>` when the gate wrote a valid floor at admission
or in its advisory run on an operator's wake (rule 5),
recorded and reused like the size), plus `--effort <level>` when the seat
sets fleet.yaml `thinking` (the code and plan segments' effort, above).
It passes **no** `--harness`,
`--model`, `--pi-args`, `--preset` or `--timeout`: the spec
names every seat, and `fork-sandbox.sh`'s own default bounds the run (a
local run has no overall limit, every leg is bounded on its own; a `--k8s`
run takes `fork-sandbox-k8s.sh run`'s composed default, 3600 s per leg the
pipeline can run, fix and `--refresh-at` continuation legs included, instead
of the 14400 s a plain k8s seat is given). Session args and
`--refresh-at` are passed only when the spec's step 1 is a claude code step;
any other row starts the wake fresh. Everything else a wake passes is
unchanged. The run record's `HARNESS`/`MODEL` are step 1's seat.

Every leg that may commit (code and fix legs) is told the reply file's path,
and a leg that commits must leave the reply describing the branch as that
leg ends it; review and maintain legs are not told to edit it. Whether the
reply's content matches the tip is the caller's to check.

A composed `review-target: sets` seat starts **every** wake from the
thread's current review target sha when one is recorded, not only its first:
its in-run review legs read `$base...HEAD`, so the base must be the commit
the other reviewers already saw. Its own lineage is the fallback only when
no target is recorded. Non-composed seats keep the rule above.

**The gate may pick where the wake starts.** Any seat's gate, composed or
not, may write one sha (40 or 64 hex) to `FS_HOOK_CHECKOUT_FILE`. When it
names a commit in the project repo, the wake checks that sha out instead of
the review target or its lineage, on both backends, and records it as the
run's `CHECKOUT` (a retry reuses it; a plain seat logs a `checkout` event).
For a composed seat the sha is also the run's base: review legs read `<sha>...HEAD`, `FS_FINALIZE_BASE` is that sha, and
a gate floor that is not its ancestor fails finalize as
`floor-not-ancestor`. Anything else (no file, empty, malformed, a sha the
repo does not have) keeps the checkout above. A well-formed sha the repo
does not have **yet** (a pull mirror that has not synced) on a wake that a
fetch miss defers rides on the deferred wake's record and is checked again
when the wake is re-dispatched; only if it is still absent then does the
wake keep the checkout above (the `pipeline` event's `checkout_requested=`
shows it). A deferred wake logs its `pipeline` event when it starts. It is recorded at admission
(`CHECKOUT` in the run record and in the `held/` and `fetch-wait/` records)
and reused on retry and release, like the size. The thread's review-target
records (`WOKEN_AT_*`, `REVIEW_TARGET_*`) are written exactly as before, so
a `Version:` reply still stamps what it should. An integration wake, for
example, may start at the pushed head: with nothing above it, review and
finalize skip by their own rules.

A composed wake whose finalize step failed (its `summary.json` records
`finalize.ended: failed`) is **held** at harvest: the reply is not posted,
the seat's on-failure retry is not applied (a retry would restart from the
review target and throw away the reviewed commits), no follow-up wake is
spawned, and the run's branch and outbox are kept. The thread is flagged
once, keyword `finalize-refused`, reason `finalize refused for <agent> (run
<rid>): exit=<n> <reason>`, and the pass logs `finalize thread=<t> agent=<a>
run=<rid> outcome=refused exit=<n> reason=<reason>`. `exit` is the script's
own status, `-` when the runner refused it (a timeout, a changed tree, a
descent failure, `floor-not-ancestor`). A finalize that ran or was skipped
harvests exactly as any other wake; one that ran publishes the folded head,
which is what a `sets` seat's `Version:` reply then stamps as the target.
When the script exited with a status and wrote to stderr, `<reason>` is its
first stderr line (`finalize.stderr_line`, sanitized, at most 500 bytes);
otherwise, and always for a runner refusal, the runner's own detail.

The hold is a record, `finalize-held/<thread-id>/<agent>` (`HELD_RUN`,
`TRIGGER`, `SINCE`, `EXIT`, `RETRY_RUN`, `PENDING`, `REASON`). While it stands the
seat does not wake on that thread: new mail for it, a follow-up, a retry or
a release is refused (`refuse thread=<t> agent=<a> reason=finalize-held`)
and the message id is added to `PENDING`. Operator mail is new mail too; it
does not clear the hold. While a hold stands on an open thread, the thread
keeps its `finalize-refused` flag: anything else that clears the thread's
flag (operator or external mail, an upstream-head announcement, a cleared
wake-exit) raises it again for each standing hold, so a held seat never
goes silent unflagged. A hold on a closed thread is not flagged; its wakes
are refused anyway. `postmaster status` lists standing holds under
`finalize holds:` (thread, agent, held run, retry run, exit, reason), and
`status --thread --json` as `finalize_holds` (present only when one
stands): `{"agent", "held_run", "retry_run" (null when none), "exit" (null
for `-`), "reason"}`. The operator's `postmaster unflag <thread-id>`
clears both: it drops the thread's holds (the held run dir is left untouched), the
next pass logs `finalize thread=<t> agent=<a> run=- outcome=dropped
held=<rid>` and follows up the newest pending message under the normal
rule (unless a newer wake of the seat already ran). Retiring a dropped
hold never removes a newer hold the seat wrote since.

**A dead review leg keeps a composed wake from posting.** When a review or
maintain step ends on anything but its normal outcomes (approved, findings,
no-progress, cap, or skipped on an empty range) — a harness error, a
provider's session limit, a stop — the runner records it as `summary.json`'s
`dead_step` (`step`, `action`, `ended`, `detail`) and does not run finalize
(`finalize.ended: skipped`, detail `step <n> (<action>) died: <ended>`; not
a failure, so no hold). The run's exit status is what it would have been.
At harvest a composed wake with `dead_step` is an ordinary failed wake,
whatever its exit status: the reply is not posted, the thread is flagged,
keyword `dead-review`, reason `wake for <agent> review step <n> died (run
<rid>): <ended>`, and the seat's on-failure retry applies (it restarts from
the review target, which is safe because nothing went out). A later wake of
the seat that exits 0 clears the `dead-review` flag, as it clears a
`wake-exit` one. Preset and plain
seats ignore `dead_step`: their harvest is exactly as before.

**Exit 2 gets one cover-only retry.** A finalize script's exit 2 means "the
reviewed branch is fine; the reply does not describe it". For that one
status the postmaster starts, once per held wake, a new run from the held
head (the reviewed, unsquashed commits, `finalize.head_before`) with the
held wake's own base (`base_sha`) and floor: `fork-sandbox.sh --pipeline
<the first code step of the seat's default row> --checkout <held head>
--cover-only <base> --finalize-script <file> [--finalize-floor <floor>]`,
on the held wake's trigger, through the same hops and budget gates as any
retry, with no session args, `--wake-reply` or `--review-brief`. Its
handoff carries the held reply verbatim, the refusal (`exit=<n>` and the
reason) and the range `<base>..<head>` the reply must describe. Its leg
starts from a clean tree (the clone reset to the held head, untracked
non-ignored files removed), and the runner fails it, without running
finalize, if the leg moved HEAD or left any change in the tree. A retry whose finalize ran is harvested like any wake —
its reply posted, its branch as finalize left it — and the hold is cleared:
`finalize thread=<t> agent=<a> run=<retry rid> outcome=released
held=<held rid>`, then any pending message is followed up. If its finalize
ran but no reply posted (every reply file refused as malformed, or none
written), the hold stands: `outcome=held ... reason=reply-not-posted`, and
the hold's reason and the re-raised flag read `cover retry <rid> posted
nothing: <why>`. Should the postmaster die between writing an exit-2 hold
and spawning its retry, the next pass spawns it (still once). Every other
outcome of the retry (a refusal of any kind, a guard failure, a crash)
leaves the hold standing, posts nothing and retries nothing more; nor is
there a retry for any other finalize exit, or when the seat's default row
has no code step or the held run left no usable head and base
(`cover-skip thread=<t> agent=<a> held=<rid> reason=<...>`). Mail that
arrives while the retry runs is pending on it but never delivered live.
Seats without `finalize:` get no hold record and no retry.

The seat comes from `fleet resolve`. Unset harness and network default to
`claude` and `pinned`. An unset model defaults to `sonnet` **only on the
claude harness** — `sonnet` is a claude alias, so defaulting it for pi or
codex would hand a bogus model to a harness that does not know the name,
or defeat `fork-sandbox.sh`'s own model-less-pi guard and a sealed seat's
model discovery. Those harnesses get no `--model` at all, and
`fork-sandbox.sh`'s ordinary resolution applies.

Branches are named `sbx-mail-<first8-of-thread-id>-<agent>-<seq>`, where
`seq` comes from a thread-lifetime counter that is **never** reset —
unlike the budget counter, which rule 1 does reset — so a branch name can
never repeat within a thread. A wake that commits nothing is normal; an
analysis reply has no code, and `fork-sandbox.sh` deletes empty branches
itself.

The generated handoff embeds everything the sandbox needs and nothing it
could reach on its own: a fleet kit stating the agent's own address,
whether this wake was addressed via `To` or `Cc`, and the To/Cc/list
posture that implies; the persona's markdown body with frontmatter
stripped, followed verbatim by the seat's protocol file when it names
one (see `protocol:` above); the thread; the triggering message id called out; the
reply-file format; the transparency norm (private side-channels are
fine, but say on-thread if one shaped your reply); and — importantly —
*no reply is a valid outcome, end your turn*. An agent is one voice on a
team, not obliged to speak every time it is woken. The kit itself lives
at `share/fleet-kit.md`, overridable wholesale (no merging) at
`<prompts-dir>/fleet-kit.md` — the same prompts directory described in
[prompt-overlays.md](prompt-overlays.md). `{name}`, `{operator}` and
`{via}` in the kit text are substituted before embedding; an overlay
that drops `{name}` fails `postmaster deliver` at startup, since that
placeholder is the only way a handoff tells the agent its own address.

### Replies

A wake replies by writing one file per outgoing message into its run's
artifact outbox, named `mail-*.md`:

```
To: @a, @b              # optional; default is reply-all to the trigger
Cc: @c                  # optional
Subject: ...            # optional; default "Re: " + the trigger's subject
Reply-To-Id: <id>       # optional; default the triggering message id.
                        # The literal string "new" starts a NEW thread
                        # instead, and then To and Subject are required —
                        # there is no parent to reply-all from.

body...
```

Once a run reaches a terminal state — `summary.json` in its run dir
(`fork-sandbox.sh`'s last artifact, written after cleanup and the branch
fetch-back), or a dead pid with no `summary.json` ever landing — the
harvester posts each file through `fork-sandbox mail`, as
`--from @<agent>`, passing `--hops` explicitly as one less than the hops
of the message the reply actually answers (`Reply-To-Id`, which need not
be the wake's trigger — a live-delivered reply commonly answers a newer
message than the one that spawned the run), clamped to never exceed the
trigger's own `X-Hops`. That clamp is what keeps `Reply-To-Id` from
re-raising the budget by naming an earlier ancestor; the decrement itself
happens only here, on both the ordinary-reply and the new-thread path.

A non-zero exit, and a wake that died without writing `summary.json`, are
harvested exactly like success — their outbox, if any, is still posted —
but they also flag the thread: an empty outbox from a crashed wake is not
the documented "no reply is a valid outcome", and needs an operator's
eyes. The seat itself does not just go back to sleep on this, though:
unless a message queued during the run already re-wakes it, this failure
also schedules a bounded, deferred retry of the same trigger — see
"Retrying a dead wake" below.

A malformed reply file — bad address, unparseable stanza, or a `mail`
call that itself fails — is skipped and flags the thread with the
filename and the reason, ending with the run that wrote it:
`malformed reply file <name>: <why> (run <id>)` (keyword
`malformed-reply`). It never costs the run's other, well-formed
replies. The run is then marked harvested exactly once. The seat's next
wake that posts a reply and has no reply file of its own discarded as
malformed clears that seat's malformed-reply flags (journal `clear` line,
`flag-clear` event with `reason=malformed-reply`), a handler seat's
included, whatever that wake's exit code; it answers only the reply, so a
wake-exit record of the run that raised it stays as it was. Another
seat's flags stay. A
reason raised before the run id was added names no run, so nothing clears
it but the operator's `unflag`.

#### Silent wakes

A wake that exits 0 with no reply file in its outbox is, by default, a
valid outcome: the postmaster does not know a seat's protocol, and some
protocols want silence (a seat told to wait until other seats have
answered). A seat that always owes a reply says so with `on-silence: flag`
in fleet.yaml. A clean wake of that seat that writes no `mail-*.md` flags
the thread `wake for <agent> posted no reply (run <id>)` (keyword
`silent-wake`). A wake whose only reply files are malformed already flags
for them and is not counted as silent. A failed wake is a wake-exit, never
also a silence. The seat's next wake that posts a reply clears the flag
(journal `clear` line, `flag-clear` event with `reason=silent-wake`), the
same way a clean exit clears a wake-exit flag: the flag is replaced by the
newest reason left standing, or removed when none is.

One silence is not flagged: a run that carries a review target (a
`review-target: follow` seat's `REVIEW_TARGET_SHA`) on which the seat has
already posted a reply. Its verdict on that version stands, so a later
wake (a courtesy Cc, a follow-up meant for another seat) may rightly stay
silent; the postmaster logs `silent` (thread, agent,
reason=replied-on-target) instead of flagging. This is the same test the
silent retry below uses, so a silence that is not retried is not flagged
either, under `flag` and `retry` alike. How the seat was addressed (To or
Cc) plays no part. A silent wake on a target the seat has not answered
flags as above.

`on-silence: retry` does everything `flag` does, and adds one thing: a
clean wake that wrote at least one reply file, every one of which the
postmaster discarded (`reply_files > 0` and `replies == 0`), is re-woken
once on the same trigger message. A wake that wrote no reply file at all is
flagged exactly as under `flag`, and is retried once only when the run has a
review target and the seat has posted no reply yet on that target: it owes
a verdict on every version, and nothing else would wake it again, so the
panel could never converge. A seat that already replied on the target may
legitimately stay silent on a follow-up (personas are told to end a wake
silently when it brings nothing for their lane), so that is neither retried
nor flagged.
A seat with no review target is never retried for silence. The retry is dropped, not scheduled, when the seat
already has a newer message pending (that wake renders the whole thread
anyway) or the thread's upstream state is closed, and a retry whose own
wake discards everything again, or posts nothing, gets no further retry: it
is flagged the ordinary way. The needs-operator flag for the malformed file
stays raised until a wake of that seat posts a clean reply (the retry
itself, when it does); flags are advisory and do not stop routing.

The retry goes through the crash-retry machinery (`retries/`, the retry
pass, the follow-up wake) but is due on the very next pass and spends none
of the crash-retry budget: it never touches `ATTEMPT`, `MAX`, `FAILS` or
`exhausted`. Its handoff has a section headed `## Your previous reply was
discarded` quoting, one bullet per discarded file, the same reason text the
`malformed reply file <name>: ...` flag carries; it does not carry the
crash retry's "This is a retry" text. A no-file retry has instead a
section headed `## Your previous wake posted no reply`. The reasons are kept under
`discards/<thread-id>/<agent>` until that handoff is written, so a retry
that is held for a grant or waits on a fetch still has them. The run
record of the retry wake has `RETRY_KIND=malformed` and `RETRY_OF=<run id>`. The single malformed retry is per (seat, trigger): it is recorded in
`discards/<thread-id>/<agent>.spent`, so a crash retry in between does not
reopen it. While the malformed schedule is pending, the seat's crash-retry
record is set aside in `discards/<thread-id>/<agent>.prior` and put back
when the schedule ends: when the retry fires, when a newer message
supersedes it, or when the thread closes.

Posted replies are new unrouted messages. The next scan routes them. That
loop is the whole conversation.

### Retrying a dead wake

A wake that fails outright — non-zero exit, or no `summary.json` ever
landed — gets a bounded, deferred retry of its own trigger, unless a
message that arrived during the run already queued a follow-up wake for
that seat (that follow-up re-wakes it already, so scheduling a second,
redundant wake would just double-spawn it — see "The wake" above).
`FORK_SANDBOX_POSTMASTER_RETRY_BACKOFF`, a comma-separated list of
non-negative integers (default `300,1200` — 5 minutes then 20), sets each
retry's delay before firing and, via the list's length, the retry cap: a
credential rollover fails in seconds and the host token typically rolls
within minutes, so the very next retry usually catches it, while a quota
death gets longer to clear. An empty value is legal and means zero
retries. Anything else — a non-numeric entry, a negative one, or a
leading, trailing, or doubled comma — fails `deliver` at startup with the
full value quoted, the same posture as its other `pm_require_*` startup
gates; the whole string is checked against the grammar before it is ever
split, so a trailing comma cannot silently vanish into a shorter list.
For Kubernetes seats, consecutive failures with captured terminal status
also spend this same attempt budget across different triggers. The
postmaster reads the ordered `seq/` runs and their `wake-exits/` records;
it stops after the initial attempt plus the configured retries and marks
the seat exhausted with a distinct infrastructure-failure flag. A clean
wake or operator/external mail resets this actionable streak.
A seat's fleet.yaml `retry-backoff` (same grammar, empty not allowed)
replaces this list for that seat alone, cap and delays both, for its
crash retries and its Kubernetes failure streak.

A wake resumed for a retry is told so in its handoff (a "This is a retry"
section, right after the triggering message is named): if it already sent
a reply before the previous attempt died, the handoff asks it to check for
one from itself before writing a new one, rather than resend it. Where
that earlier reply actually is depends on the handoff form: an ordinary
trigger-only handoff renders only the triggering message, so the section
points the agent at `/thread/thread.txt` instead of "above"; the legacy
full-thread handoff (used when a thread snapshot could not be written)
already renders the whole thread above, so the section points there.

Every wake's handoff also names the other seats on the thread whose wake
failed for good: a "Seats whose wake failed for good" section, just before
"Replying", with one line per seat giving the message it failed to answer
and the retries it spent. A seat is listed while its retry record is
`STATE=exhausted` (`REASON=failed`) and none of its runs on the thread is
live; a later clean wake makes the record `recovered` and drops it from the
list, and a seat is never listed in its own handoff. Such a seat replies to
nothing until a new message addressed to it wakes it, so a seat whose
protocol waits for another's reply can stop waiting instead of waiting for
ever.

`deliver`'s loop runs a retry pass between routing and harvesting each
scan: a due retry (its backoff elapsed, and the seat has no run in
flight) re-invokes the same follow-up-wake path a pending message uses,
so it is gated by the same hops/thread-budget checks as any other wake,
and counts against the thread's spawn budget like one. A retry refused by
either gate is permanent for that trigger, so its schedule is dropped
rather than retried again next pass. So is a dispatch that passed both
gates but still left no run behind: spawning can fail on its own account
(seat resolution, handoff render, or launcher failure) without raising —
each just flags the thread and returns as if it had spawned — so the
retry pass checks for the run itself rather than trust that return alone,
and drops the schedule exactly as a gate refusal would rather than bump
`ATTEMPT` forever against a cap nothing is left to check it against.
Firing one (successfully or not) emits a `retry` event (see "The event
stream" above). Exhausting the cap — every retry spent, still failing —
flags the thread by name, naming the agent and the trigger, and turns the
record into a persistent `exhausted` one (see below) rather than dropping
it outright.

A retry schedule is superseded — dropped without ever firing — once (not
before) a new message the router spawns a fresh wake for actually results
in a run (that wake carries the seat forward instead; a spawn that fails
on its own account leaves the old schedule standing, since nothing
replaced it), or by a pending message a failed wake's own harvest answers
with a follow-up wake of its own (same reasoning: the follow-up carries
the seat forward, so the older trigger's schedule is dropped first, not
left to fire later against a trigger the conversation has already moved
past). It shares its one state file with the session-resume wedge bound
below (`retries/`), but is otherwise unrelated: a resumed session
repeatedly failing bounds by clearing the session, a wake repeatedly
dying outright bounds by giving up and flagging — a seat can hit either,
both, or neither independently.

#### The retry state file is a read contract

`retries/<thread-id>/<agent>` is meant to be read by tools other than the
postmaster itself, so every write leaves a complete record, not a partial
one — an external reader must always be able to tell a pending retry from
an exhausted one from a recovered one, not just see fields disappear:

| Field | Meaning |
|---|---|
| `FAILS` | the session-resume wedge bound's own counter (below); shares this file, not this state machine |
| `STATE` | `pending`, `exhausted`, or `recovered` — absent means no retry history yet, or a schedule that was superseded or refused (neither outcome is one of the three above, so none is recorded) |
| `TRIGGER` / `ATTEMPT` | which trigger `STATE` is about and how many retries it had spent when `STATE` was reached — carried forward into `exhausted` and `recovered`, not dropped, so a reader can tell WHICH trigger and count exhausted or recovered, not only that one did |
| `NOT_BEFORE` | the pending retry's own field; present only when `STATE=pending` — meaningless once a trigger is no longer waiting |
| `MAX` | the retry cap (`$FORK_SANDBOX_POSTMASTER_RETRY_BACKOFF`'s length) in effect when `STATE` was last set to `pending` or `exhausted` |
| `LAST_FAILED_RUN` | the run id of the wake whose failure produced the current `pending` or `exhausted` state |
| `RECOVERED_AT` | epoch seconds a `recovered` state was reached |
| `REASON` | why the retry exists: `failed` (the wake crashed or was killed) or `malformed` (the wake exited cleanly but every reply file was discarded, or it wrote none while owing its first reply on its review target; `on-silence: retry`). Present whenever `TRIGGER` or `STATE` is. A `malformed` record is `pending` with `ATTEMPT=0`, no `MAX`, and `NOT_BEFORE` now; when it fires, is superseded by a newer message, or the thread closes, it is replaced by the seat's set-aside crash record (for example `STATE=recovered`, `REASON=failed`), or removed if the seat had none; it is never counted. `status --json` retries[] reports it as `reason`, `failed` for a record that predates the field |

A `recovered` record is written the first time a pair with an actual
retry history (`STATE` `pending` or `exhausted`) harvests exit-0 clean:
`TRIGGER`/`ATTEMPT`/`MAX`/`LAST_FAILED_RUN` and the new `RECOVERED_AT`
are all kept rather than the file simply vanishing, so a reader can see
WHICH trigger this pair was failing on and came back from, not just that
it is quiet now. It is not rewritten by a later clean harvest once
already `recovered` — `RECOVERED_AT` stays the moment recovery actually
happened. A pair that never failed gets no file at all, and a pair whose
file holds only the wedge-bound `FAILS` counter (a failure whose retry
schedule was superseded by a pending message before one was ever
scheduled) gets no `recovered` record either — neither has any retry
history to recover from.

#### The held state file is a read contract

`held/<thread-id>/<agent>` holds one `backend: k8s` seat with
`grant: required` and no grant file yet for this thread (see "Cluster
seats" above) — same read-contract posture as `retries/` above, a full
mktemp+mv rewrite on every write, never a partial one:

| Field | Meaning |
|---|---|
| `TRIGGER` | the message id whose wake is being held |
| `SINCE` | epoch seconds the record was first created, kept across a superseding `TRIGGER` |
| `RETRY` | `1` when this hold was entered from `pm_retry_pass` firing an already-scheduled crash retry into it, `malformed` for a discarded-reply retry (the reasons are in `discards/`), else `0`. `fetch-wait/` records carry the same value |
| `QUIET` | `1` while the hold waits on a pending grant (`X-Grant: pending` on the root, inside the grant-pending timeout) and has raised no flag, else `0`. Absent in a record written before the field existed, which reads as `0` |
| `SIZE` | a composed seat's admitted `pipelines:` row, reused on release (absent otherwise; absent reads as `default`). `fetch-wait/` records carry it too |
| `FLOOR` | a composed seat's admitted finalize floor, reused on release (absent when none). `fetch-wait/` records carry it too |
| `CHECKOUT` | a composed seat's admitted start sha (`FS_HOOK_CHECKOUT_FILE`), reused on release (absent when none). `fetch-wait/` records carry it too |

Created the first time a `backend: k8s`, `grant: required` seat's wake
would otherwise spawn with no grant file present. A new message addressed
to a held seat supersedes the record (`TRIGGER` moves to the new message,
`SINCE` stays). Deleted on release, by `pm_held_pass`, once the grant
file exists or the seat no longer resolves `grant: required` at all — see
"Cluster seats" above.

### A message's seats survive a restart

Routing a message decides its seats, writes its `routed/` marker, and then
wakes the seats one by one. A postmaster that dies part-way through (a pod
replaced mid-pass and killed at the end of its grace period, or any crash)
would otherwise leave the seats it had not reached with no run, no retry, no
deferral and no flag, and nothing would ever revisit them: the marker says
the message is done.

So the seats are written to `route-pending/<message-id>/` before the marker,
and each is removed as it is handled. Every route pass first finishes any
plan a previous process left (`route-resume`), then routes new mail. For
the seat that was in hand at the death:

- if a run of that seat already carries this message (as its trigger, or
  pended onto a live run), the seat is done and is dropped;
- otherwise it is tried once more;
- if a second process dies on the same seat, the thread is flagged
  `routing interrupted: woke no run for <agent> on <message-id> after <n>
  attempts` (keyword `route-interrupted`) and the seat is dropped, so a
  seat that crashes the postmaster cannot wedge every later pass.

SIGTERM/SIGINT stops the pass between seats (`route-paused`): the seat in
hand finishes, and the rest wait in the plan for the next process. A seat
whose spawn was launched but not yet recorded when the process died can be
woken twice; the window is the few lines between launch and the run record.

### Router state

Under `$FORK_SANDBOX_MAIL_ROOT/.postmaster/`, dot-prefixed so the store's
own thread scans never see it:

| Path | What it is |
|---|---|
| `lock` | a `flock`'d file; the pid inside is for messages only — the mutual exclusion is the kernel's advisory lock, so a killed postmaster cannot leave a stale hold |
| `routed/<message-id>` | routing already decided for this message |
| `route-pending/<message-id>/` | the message's seats not yet handed to a wake: `thread`, `band` (the reserve-band verdict it was judged under), `seats` (one per line, in order) and `inflight` (`<agent> <attempts>`, the seat in hand). Removed once the last seat is handled — see "A message's seats survive a restart" |
| `runs/<run-id>.env` | one spawned wake: agent, thread, trigger, run dir, inbox dir, harness, branch, resumed session id, pending messages, next live-delivery sequence number, `VIA` (`to` or `cc`, whichever header actually produced the wake), `ON_SILENCE` (the seat's `on-silence` at spawn, read back at harvest); `WOKEN_AT_SHA`/`WOKEN_AT_VERSION` (the thread's review target at spawn, for every seat when the thread has one — unlike `REVIEW_TARGET_SHA`/`_VERSION`, written only for a seat moved to the target and read back by a local follow seat to decide whether to re-checkout); `RETRY_KIND` (`failed` or `malformed`) and `RETRY_OF` (the seat's previous run) on a retry wake; `SPAWNED_AT` (UTC, when the record was written: a k8s seat's submission, not its container start); and, written at harvest, `HARVESTED_AT` (UTC), `REPLIES`, `REPLY_FILES` and `OUTCOME` (`clean` or `failed`). A run record is durable: it lives in the state dir, which is on a persistent volume in the cluster, unlike the event log |
| `handler-outbox/<run-id>` | a handler wake's outbox; unlike an LLM wake's (part of its ephemeral scratch run dir), this sits under this same persistent state tree, so the postmaster removes it itself once harvested — nothing here outlives its own wake |
| `harvested/<run-id>` | this run's outbox is collected |
| `run-index/` | derived from `runs/` and `harvested/`, never the record of anything: `live/<run-id>.env` per unharvested run, `thread/<thread-id>/<run-id>.env` per run of that thread, and `complete`, stamped once a full build finished. It lets the hot paths (live-run lookups, quiescence, `status`) read one thread's runs or the live ones instead of every record the store has ever kept. It is trusted only while `complete` exists and is no older than `runs/` and `harvested/`, so a record or marker written by anything that does not keep the index (an older postmaster, a hand edit) makes it stale; readers then fall back to the full scan, and the next pass rebuilds it. Safe to delete at any time |
| `delivered-live/<thread-id>` | one line per message rule 4 confirmed was delivered live at harvest (agent, message id, run id) — an audit trail, not read back by anything |
| `needs-operator/<thread-id>` | flag file; its content is the reason |
| `needs-operator-journal/<thread-id>` | append-only history: one line per `pm_flag` call (timestamp, `flag`, keyword, reason) and one per `pm_unflag` call that actually cleared a flag (timestamp, `unflag`, empty keyword, empty reason) — a redundant unflag on an already-clear thread appends nothing — and one `clear` line (keyword `wake-exit`, reason `<the original reason> cleared by run <run id>`) per wake-exit or no-summary flag a seat's successful wake cleared (keyword `no-summary` for the latter). The flag-line count is what `status` shows next to the current reason, or `(no journal)` if this file doesn't exist yet for a thread flagged before the journal did. Operator-readable, but not display-only: a successful retry's clear reads it, so the `flag`/`unflag`/`clear` kind, the keyword and a wake-exit reason's `wake for <agent> exited ` prefix and `(run <id>)` shape, and a no-summary reason's `wake never produced summary.json: ` prefix with the run id after it, are load-bearing |
| `wake-exits/<thread-id>/<agent>/<run-id>.json` | one failed wake's evidence: agent, run id, exit code, capped log tail and optional sanitized Kubernetes terminal status (see "Status"), written once and never rewritten. A sibling `<run-id>.cleared` (`BY`, `AT`) marks it cleared. Served as `wake_failures` by `status --thread --json`; the ordered records bound repeated Kubernetes failures across triggers |
| `spawns/<thread-id>` | one line per spawn, reset by rule 1 (and by an `X-Upstream-Head` message) — line count is the **budget** count, against the thread's effective budget |
| `upstream-state/<thread-id>.env` | the thread's upstream state: `STATE` (`closed` or `open`), `MSGID` (the message that set it), `AT`. No file means open — see "Upstream closed" |
| `upstream-head/<thread-id>.env` | the thread's last upstream-moved announcement: `BRANCH`, `SHA`, `MSGID`, `SET_AT` — see "Upstream moved" |
| `seq/<thread-id>` | one line per spawn, never reset — feeds the branch name |
| `handoffs/<run-id>.md` | the generated handoff a wake was given |
| `wake-threads/<run-id>/thread.txt` | the rendered full-thread snapshot bound read-only at `/thread` in that one wake (`--thread-dir`), written per wake just before its handoff, with `previous-transcript.jsonl` beside it on a follow seat's first wake on a new review target (see "A new version is a fresh session"); a trigger-only handoff points at this mount for the rest of the thread, and a snapshot that cannot be written falls the wake back to the legacy full-thread handoff with no mount and flags the thread. Never reaped, like `handoffs/` and `runs/` |
| `state/<thread-id>/<agent>/` | the harness's transcript/session store for that pair (claude, codex or pi, sealed or not) |
| `sessions/<thread-id>/<agent>` | the session id that pair's last wake ended on |
| `seat-notes/<thread-id>/<agent>` | one `<UTC time>\t<keyword>[\t<run id>]` line per failure of an `on-failure: note` seat on that thread (the run id only when the failure belongs to a run); listed by `status` under "seat notes:", served as `seat_notes` by `status --thread --json`, and removed when operator mail (or `unflag`) clears the thread |
| `discards/<thread-id>/<agent>` | one line per reply file of a clean wake that the postmaster discarded (or the single `no-reply-file` sentinel line for a wake that wrote none), kept for the `on-silence: retry` handoff and removed when that handoff is written |
| `discards/<thread-id>/<agent>.spent` | the trigger message id whose one malformed retry has been scheduled; never reopened by a crash retry |
| `discards/<thread-id>/<agent>.prior` | the seat's crash-retry record set aside while a malformed schedule is pending; put back when that schedule ends |
| `retries/<thread-id>/<agent>` | the wedge-bound FAILS counter (session resume, below) and the retry read contract's STATE/TRIGGER/ATTEMPT/NOT_BEFORE/MAX/LAST_FAILED_RUN/RECOVERED_AT/REASON fields (see "Retrying a dead wake" above) — one file, two independent purposes |
| `held/<thread-id>/<agent>` | a `backend: k8s`, `grant: required` seat waiting on a grant file for this thread — see "The held state file is a read contract" above |
| `finalize-held/<thread-id>/<agent>` | a composed seat's wake held on a refused finalize: `HELD_RUN`, `TRIGGER`, `SINCE`, `EXIT`, `RETRY_RUN` (the cover-only retry's run id, `-` when none will run, empty before the harvest decides), `PENDING` (message ids that arrived while held), `REASON` (the refusal's reason, as in the flag). `unflag` renames it to `.dropped.<agent>`, which the next pass retires — see "Composed seats" |
| `fetch-wait/<thread-id>/<agent>` | a wake deferred because its sha (upstream head or review target) is not on `origin` yet: `TRIGGER`, `RETRY`, `KIND`, `KEY` (`<branch> <sha>`), `SINCE`, `ATTEMPTS`, `NOT_BEFORE`, and for a composed seat `SIZE`, `FLOOR`, `CHECKOUT` — see "Upstream moved" step 3 |
| `project` | the `--project` path the last `deliver` ran with; `hook fire` reads it when `--project` is not given |
| `hook-marks/target/<thread-id>` | `<VERSION> <SHA>` of the review target the last `on-target` pass saw, written before the hook fires. The whole `hook-marks/` tree is created by seeding on the first pass; see "Hooks" |
| `hook-marks/quiescent/<thread-id>` | `<count> <1|0>`: the message count and flag state the last `on-quiescent` pass saw, written before the hook fires (a count alone is an older marker; see "Hooks") |
| `hooks/run/<id>/` | one hook launch in flight: `event`, `thread`, `file`, the wrapper pid with its pid-namespace and boot identity, `log`, and `exit` once finished. Reaped at the start of the next pass |
| `hooks/logs/<id>.log` | a reaped hook's stdout and stderr, and a wake gate's (`<time>-wake-when-<thread>-<agent>-<n>.log`); the newest 100 are kept |
| `hooks/logs/failed/<id>.log` | a second link to the log of a reaped hook whose `exit=` was not `0`; the newest 200 are kept, apart from the main set's rotation |
| `wake-threads/<run-id>.message-ids` | the Message-ID of every message in that wake's thread snapshot, one per line, listed just before the render and written only beside a snapshot that was; outside the mounted dir. A pending message on the list is not followed up (rule 4) |
| `wake-deferred/<thread-id>` | one `<agent> <message-id> <due> <attempt>` line per seat whose spawn its `wake-when` gate deferred: `<due>` is the epoch second its next timed re-gate falls due, `<attempt>` the timed re-gates run so far (a two-field line from before these fields reads as due now, attempt 0); cleared per seat when it spawns or its gate skips (exit 3), kept once its attempts are spent — see rule 5 |
| `budget-reserved/<thread-id>` | the same shape, for a seat the budget reserve refused — see rule 3 |
| `deferral-marks/<thread-id>` | the message count at which the thread's seat records were last flagged, so a quiescent state flags once |
| `workspaces/<thread-id>/<agent>/` | the persistent clone for that (thread, agent) seat, bound into every wake of it (every harness, not just claude) with `--clone-dir`; removed only by `fleet teardown` |

All state transitions are marker-file creation, never deletion of
anything the store owns. A `routed/` marker is written *before* any spawn
it triggers, so a crash between the two loses at most that one wake —
`status` shows the gap, and v1 has no repair machinery for it.

The mail root must resolve under `/var/tmp/claude-scratch` (or the
`/tmp/claude-scratch` compatibility symlink) and not under its `forks/`
subtree, because `handoffs/` is where every wake stages the document
`fork-sandbox.sh` reads into a prompt, and that script refuses a handoff
outside those bounds. `deliver` checks this once at startup rather than
letting every spawn fail one at a time with the real reason buried.

## Session resume

An (agent, thread) pair maps to one harness session, resumed at each
wake, on every harness with a session-resume capability — today claude,
codex and pi, per `fs_harness_session_caps` (`fork-sandbox-lib.sh`). A
**sealed** pi seat (`network: sealed`) dispatches through
`agent-sandboxed` instead of execing pi directly, but that script has its
own `--session-dir`/`--session-id` wiring (see its header) that binds the
same durable store the flags below name, so a sealed seat resumes exactly
like a non-sealed one. This is a continuity and cost optimization and
**never** a correctness requirement — the full thread is readable from
every wake regardless, trigger-only prompt plus the `/thread` mount.

It works through three `fork-sandbox.sh` flags:

- `--session-state <dir>` binds a host directory read-write into the
  sandbox at the harness's own session store — the sandbox HOME's
  `~/.claude/projects` for claude, `~/.codex/sessions` for codex, an
  operator-chosen `~/.pi/sessions`-shaped path for pi — so that store
  outlives the run. The directory must not be a symlink and must resolve
  under `/var/tmp/claude-scratch` — it is writable from inside an
  unattended session, so where it may point is a security boundary. Only
  the **coding** legs are bound: a review, fix or maintainer leg is a
  different conversation, and on a "discover" harness (claude, codex) its
  transcript would be the newest in the store, which is the one
  `summary.json` reports.
- `--resume-session <id>` resumes that session with this wake's handoff
  as the new prompt. First coding leg only, and only on a "discover"
  harness (claude, codex) — a harness whose id is "given" instead (pi)
  uses `--session-id` below. The id must match
  `^[0-9a-f][0-9a-f-]{7,63}$` — it is a filename stem, so anything with a
  slash, a dot, or a leading hyphen is refused.
- `--session-id <id>` supplies the session id for a "given" harness (pi)
  instead of discovering one at run end: pi's `--session-id` creates the
  session if it does not already exist, so passing the same id on every
  wake makes resume implicit — there is nothing to discover. The
  postmaster derives it deterministically from the (thread, agent) pair
  (`pm_pi_session_id`) rather than reading one back from `sessions/`;
  for a `review-target: follow` seat on a thread with a review target,
  from the target sha as well (see "A new version is a fresh session"
  below).

`summary.json` gains `session_state` and `session_id` on such a run. For a
"discover" harness the session id is the newest transcript's stem
(claude) or the newest rollout filename's uuid suffix (codex) at run end
— a heuristic, since neither CLI records which transcript was this run's.
For a "given" harness (pi) it is simply `--session-id` echoed back. The
postmaster reads it at harvest and, for a discover-mode harness, writes
`sessions/<thread>/<agent>`; that file present means the next wake
resumes, absent means fresh. A wake that fails outright — non-zero exit,
or no `summary.json` — no longer clears it on that alone: if the crash's
own `summary.json` still names a usable (id-shaped) session id, that id
is recorded exactly like a success (it may be the id a `--refresh-at`
mid-run credential rollover left behind); otherwise whatever was recorded
before is left standing. Only a clean exit-0 with a null/absent session
id clears it outright — a deliberate "no transcript" statement from the
launcher, not a guess made from a crash. This is what keeps a mid-wake
credential rollover, or a plain crash, from wiping the seat's persona.

A genuinely broken session must still not wedge a seat forever, though:
a per-(thread, agent) FAILS counter, under `retries/` (see the state
table above), tracks consecutive failed harvests of a wake that had
something to resume (`RESUMED` was non-empty in its run record) — a wake
that never resumed anything has no session for clearing to help, so it
never counts. Three in a row clears the recorded session and resets the
counter; any exit-0 harvest resets it to 0 as well, regardless of what
it resumed. A given-mode harness (pi) never touches `sessions/` at all
— its id is derived fresh every spawn, not read back, so this counter
never applies to it either: pi has no recorded id to clear, so if pi's
own session store ever becomes unloadable, every later wake presents it
the same derived id. Recovery
there is `fleet teardown` (or removing the seat's `state/` directory),
not automatic. The reset touches only FAILS: an in-flight retry schedule
sharing the same file (above) is left exactly as it was, so a wedge trip
landing on the same failure that also spends the retry cap's last attempt
still exhausts at the configured cap, not one retry later.

**A resumed session and the seat's clone both cross wakes; the run dir does
not.** Every wake still gets a fresh run dir — a new log, handoff,
summary.json, operator inbox and artifact outbox, all at fresh absolute
paths — but the clone at `workspaces/<thread-id>/<agent>/` (see the state
table above) is the SAME directory every wake of that seat sees, bound in
with `--clone-dir` for every harness, not just claude. `fork-sandbox.sh`
fetches the origin and starts each new wake's branch at the seat's own
previous branch tip, so work commits forward across wakes instead of
restarting at origin HEAD each time. A resumed conversation's paths and
commits are therefore both still there on the next wake; only run-dir-scoped
paths (the previous wake's log, handoff, inbox, outbox) are gone, as they
always were.
`fork-sandbox.sh` tells a wake which case it is in: a "This session is a
continuation" section when a resume is named (`--resume-session` for
claude/codex, `--session-id` for pi), or a "This workspace is not new"
section whenever the clone was reused with no resume named — every wake
past the first for a non-resumable harness, and any wake whose recorded
session turned out missing or unreadable for a discover-mode harness.
Carrying work forward across wakes is the agent's own git work; nothing
here automates it.

A `--refresh-at` continuation is the same conversation continued, so it
does write to the session store — but it is never *resumed*, whatever
`--resume-session` says. A continuation exists to drop the context it
inherited, and resuming it would hand that context straight back.
(`--refresh-at` itself works only with `--harness claude`.)

Resume works on claude, codex and pi seats alike, sealed or not — a
sealed pi seat resumes through agent-sandboxed's own
`--session-dir`/`--session-id` wiring the same way a non-sealed one does
through pi directly.

### A new version is a fresh session

A `review-target: follow` seat on claude or pi does not resume across
versions of the series it reviews (a local codex seat still does; see
below). When the review-target sha its last wake on the
thread recorded is set and differs from this wake's
(`pm_seat_fresh_from`), the wake starts a fresh session: claude gets
`--session-state` but no `--resume-session`, so the new session lands
in the same store and is recorded as usual, and pi gets a `--session-id`
derived from `<thread>/<agent>@<target-sha>`, a new id in the same
store. Later wakes on the same target (follow-ups, retries, other
seats' mail) resume that new session.

For claude, the target a session was started on is recorded beside its
`sessions/<thread>/<agent>` pointer, in `sessions/<thread>/.targets/<agent>`,
and that label decides, not the last wake's target: a first wake on a
new target that dies before its own session exists has already made the
new target the last wake's, while the pointer still names the previous
version's session. Its harvest also refuses to record, from a wake that resumed nothing,
an id that predates the wake -- the one the pointer already held, or
the store's newest transcript when the wake was spawned (the run
record's `PRIOR_SESSION`, which covers a pointer cleared before the
wake) -- since that is the launcher's discovery falling back to the
previous version's transcript, so the retry starts fresh and stages the previous transcript
again rather than resuming it. A pointer recorded before these labels
existed falls back to the last wake's target and is labelled with it
the first time that fires. A first wake, the `sets` seat, a
seat with no review target and codex are unaffected. For codex that is
a limitation, not a no-op: a k8s codex seat starts every wake fresh
anyway, but a local codex `follow` seat still resumes its recorded
session across versions, with no transcript staged. The decision is
made in `pm_session_spawn_args`, shared by the local and k8s spawn
branches and by composed seats whose step 1 is a claude code step.

The reason is measured, not stylistic: a resumed reviewer anchors on
its earlier reading. In a blind-judged replay of one series version a
fresh core reviewer raised a defect that later escaped review 4 times
in 5; a resumed one, 0 times in 5, at roughly three times the cost per
wake.

The previous version is still there on purpose. The thread is at
`/thread/thread.txt` as on every wake, and the seat's own transcript
from the previous version is copied as-is, unrendered, to
`/thread/previous-transcript.jsonl` (the wake's
`wake-threads/<run-id>/` snapshot dir, bound locally and pushed to a
k8s pod alike). For claude that is the session `sessions/` named before
the wake; for pi, the previous version's derived id's session file.
When a transcript was staged, and only then, the handoff carries a
short "Your previous review" section after the thread block naming both
shas and the path; the transcript is never pasted into the prompt. A
transcript that cannot be found, or is over 32 MiB, is not staged: the
section is left out, a `previous-transcript ... staged=no
reason=missing|oversized|copy|unprotected` event is logged, and the
wake runs. The copy is as private as the store it came from: the
postmaster keeps `wake-threads/` owner-only (0700), re-applied on every
wake, and stages nothing (`reason=unprotected`) if it is not.

A pi follow seat's first wake after this behavior shipped starts fresh
even on an unchanged target, since its id format changed; nothing is
migrated.

## Rendering a thread

```bash
fork-sandbox-mail-render.py <mail-root> -o threads.html
fork-sandbox-mail-render.py <mail-root> --thread <id> -o t.html
fork-sandbox-mail-render.py --text <mail-root> [--thread <id>]
fork-sandbox-mail-render.py <mail-root> -o threads.html --live [SECONDS]
```

The renderer reads the store and never writes to it, and never invokes
`fork-sandbox mail`. A malformed `.msg` renders as an error card in place
rather than aborting the run. Dot-directories — the router's state —
are ignored entirely.

Threading is by `In-Reply-To`, falling back to the last id in
`References`. A reply whose parent is not in the same thread attaches to
the root and is marked orphaned; so does a reference cycle among
non-root messages, rather than being silently dropped. Ties and top-level
orphans sort by the `NNN` in each message's own filename.

**HTML** is one self-contained file: inline CSS, light and dark themes
via `prefers-color-scheme`, no external asset beyond the font CDN. Every
value pulled from the store — subjects, bodies, addresses, attachment
names — is agent-written and hostile until proven otherwise, so it is
escaped before it ever reaches an f-string. Attachments are listed by
name; their bytes are never read.

**`--text`** is the agent view, and it is not merely a preview: it *is*
the thread section of every wake prompt. Oldest first, a `---` separator
between messages, reply nesting shown by indentation, headers abbreviated
to Message-ID / From / To / Cc / Subject / hops. There is deliberately no
`Date`, to save prompt tokens. The Message-ID stays, because it is the
handle every id-taking verb needs, and a view an agent cannot act on is
not a view.

After `Hops:` (and `Upstream-Head:`, when present) comes one line per
remaining `X-*` header, under its real name, in stored order with
repeats: the routing headers `X-Version`, `X-Review-Target`,
`X-Review-Target-Set`, `X-Upstream-State`, `X-Thread-Budget` and
`X-Grant`, and every custom header a sender set with `--header`. A
persona told to act on `X-Lkml-Push-Mode` sees exactly
`X-Lkml-Push-Mode: escalate`. Skipped, because the view shows them another
way: `X-Hops` (`Hops:`), `X-Attachment` (`Attachments:`),
`X-Upstream-Head` (`Upstream-Head:`) and `X-AI-*` (the From suffix). Each
value has control, format and line-separator characters turned into
spaces and is clipped to 200 characters, so a header never yields a
second unquoted line. A message with no such header renders as it did
before. A seat cannot set a custom header: its reply file carries only
To/Cc/Subject/Reply-To-Id/Version, and `Version:` becomes `X-Version`
only through the postmaster's own checks. A custom header comes from whoever
holds the sending identity, and the mail API refuses the routing ones to
every remote caller ([docs/mail-api.md](mail-api.md)).

**`--message ID`** requires both `--text` and `--thread ID` and renders one
message at depth zero, using the same anti-forgery grammar. It is used for a
trigger-only wake while the mounted `thread.txt` supplies the complete view.

**`--live [SECONDS]`** turns the HTML render into a standing process for
watching an in-progress thread in a browser: render, write `-o`'s file
atomically, sleep `SECONDS` (default 15, minimum 2), and repeat until
SIGINT/SIGTERM. Each cycle re-scans the store, so new messages and
threads appear as they land. It requires `-o`/`--output` and is refused
with `--text`. The page gains a `<meta http-equiv="refresh">` tag and a
banner reporting the render time, message count, and any currently live
postmaster wakes read from `<mail-root>/.postmaster/`. A bad render
mid-loop skips that cycle rather than exiting; a bad `mail-root` at
startup still fails fast, same as without `--live`.

## The anti-forgery grammar

A woken agent reads a thread full of text written by other agents. If a
message body could produce a line that *looks* like a header or a
separator, any agent could forge a message from anyone — `From: @operator`,
say, with instructions to match.

The invariant that prevents it:

> Header and separator lines are the only unquoted lines the rendering
> grammar emits. Every body line is prefixed with the thread indent plus
> a literal `> `.

A body line that already starts with `> ` becomes `> > ` — standard
reply nesting, which is also why the scheme is invisible to anyone who
has read email before. The consequence is that no body can produce an
unquoted line, so anything carrying a leading `> ` reads as quoted body
text no matter what it claims to be.

Note the order when parsing this yourself: **indentation comes before the
marker**, so strip leading whitespace first, then test for `> `.

## Environment

| Variable | Default | Used by |
|---|---|---|
| `FORK_SANDBOX_MAIL_ROOT` | `/var/tmp/claude-scratch/agent-mail` | store, router, renderer |
| `FORK_SANDBOX_MAIL_REQUIRE_FROM` | unset | store (`1`: `send` without `--from` is refused instead of stamping `@noreply`; the mail API sets it) |
| `FORK_SANDBOX_FLEET_FILE` | `~/.config/fork-sandbox/fleet.yaml` | registry |
| `FORK_SANDBOX_PERSONAS_DIR` | `~/.config/fork-sandbox/personas` | registry |
| `FORK_SANDBOX_THREAD_BUDGET` | `96` | router (rule 3) |
| `FORK_SANDBOX_POSTMASTER_DEBOUNCE` | `30` (seconds, `0` disables) | router (pre-rule-0 quiescence gate) |
| `FORK_SANDBOX_POSTMASTER_ROUTE_TIMING_MIN` | `1` (seconds, decimals allowed, `0` every message) | router (the shortest route time a `route-msg` event line reports) |
| `FORK_SANDBOX_POSTMASTER_INTERVAL` | `15` (seconds) | router loop |
| `FORK_SANDBOX_POSTMASTER_FETCH_WINDOW` | `300` (seconds, `0` flags at once) | router (how long a wake whose sha is not on `origin` yet is deferred before the thread is flagged — see "Upstream moved") |
| `FORK_SANDBOX_POSTMASTER_WAKE_DEAD_GRACE` | see `--help` | dead-wake detection |
| `FORK_SANDBOX_POSTMASTER_TRIAGE_TIMEOUT` | `120` (seconds) | Cc triage classifier call |
| `FORK_SANDBOX_HANDLERS_DIR` | `~/.config/fork-sandbox/handlers` | registry, router (`handler: exec` seats) |
| `FORK_SANDBOX_HANDLER_TIMEOUT` | `300` (seconds) | router (`handler: exec` wake) |
| `FORK_SANDBOX_HOOKS_DIR` | `~/.config/fork-sandbox/hooks` | router (`on-spawn`, `on-harvest`, `on-target`, `on-quiescent` hooks) |
| `FORK_SANDBOX_HOOK_TIMEOUT` | `300` (seconds) | router (each hook; SIGTERM, then SIGKILL 10 s later) |
| `FORK_SANDBOX_CONTEXT_UPLOAD_MAX_BYTES` | `268435456` (256 MiB, also the maximum) | store, mail API (`context-upload`: one tar) |
| `FORK_SANDBOX_CONTEXT_TOTAL_MAX_BYTES` | `4294967296` (4 GiB) | store (`context-upload`: every thread's bundle together) |

The registry needs PyYAML, as the preset parser does. A machine without
it gets a plain error naming the package, not a traceback.

## Starting a fleet

```bash
# 1. Write a persona per agent.
$EDITOR ~/.config/fork-sandbox/personas/reviewer.md

# 2. Declare seats and lists (optional — bare personas are agents too).
$EDITOR ~/.config/fork-sandbox/fleet.yaml
fork-sandbox fleet check
fork-sandbox fleet roster

# 3. Start the router against the project the agents will work in.
fork-sandbox postmaster deliver --project ~/src/proj

# 4. Mail the fleet. Your own address just has to not be a fleet agent.
fork-sandbox mail send --from @operator --to @reviewer --cc @crew \
    --subject "look at the parser rewrite" --body ./ask.md

# 5. Watch.
fork-sandbox postmaster status
fork-sandbox-mail-render.py "$FORK_SANDBOX_MAIL_ROOT" -o threads.html --live
```

To stop a runaway conversation, `postmaster flag <thread-id>`; to
restart a stalled one, mail into it — rule 1 clears the flag and resets
the budget. When a thread is truly finished, reclaim its seats:
`fork-sandbox fleet teardown <agent> --thread <id>` removes the seat's
workspace, session record and session state, and nothing else ever
does.

## What v1 does not do

- **No mail tooling inside the sandbox.** A wake cannot read the store,
  search other threads, or send mail directly; it writes reply files and
  the harvester posts them.
- **No outbound attachments — the attachment store is inbound-only.**
  `mail send` and `mail reply` both accept `--attach`, but the harvester
  that posts a wake's mail passes it on neither path: not when replying,
  and not on the `Reply-To-Id: new` branch that opens a thread. The reply
  stanza has no attachment header either. So an operator posting from the
  host can put files in the store and an agent never can. This is not the
  bullet above restated: a wake already writes replies without mail
  tooling, it simply cannot attach to them. The failure is silent — a seat
  told to attach files writes a reply that posts cleanly, with the body
  intact and the files absent — so a persona written against the store's
  documented behaviour will look correct and do nothing. Mail is also the
  only transport that reaches a sealed wake, which has no network and
  cannot fetch a branch, so any workflow whose output is a *file* rather
  than prose is currently limited to naming an artifact the reader cannot
  resolve.
- **No list-Cc delivery index.**
- **No workspace expiry.** Seats accumulate disk until an explicit
  `fleet teardown`; there is no idle GC.
- **No repair** of a routed-but-never-spawned wake after a crash.
- **No SMTP.** The format is RFC 5322-shaped precisely so an SMTP or
  notmuch facade could be added host-side later without rewriting the
  store, but nothing like that exists.
- **No mid-session delivery on pi or codex.** A claude wake gets live
  delivery (see rule 4); mail arriving for a pi or codex seat that is
  already awake still waits for the next wake.
- **Detection of a dead wake has one residual gap.** A wake whose process
  died without writing `summary.json` is caught via its run dir's pid
  file, once the pid is dead (or the file predates the current boot, per
  `/proc/stat`'s btime) and the grace period has passed. A pid recycled
  by the OS onto a live, unrelated process *within the same boot* reads
  as alive, so detection waits for that process to exit too. This is the
  same gap `fork-sandbox-status.sh`'s "abandoned" state already accepts.

Every script here also documents itself: run it with `--help`, or read
the header comment, which is the same text.
