#!/usr/bin/env bash
# shellcheck extended-analysis=false  # dataflow analysis of this file exceeds the 3G lint budget
# fork-sandbox.sh — Run one unattended headless agent session in a sandboxed clone
#
# Usage: fork-sandbox.sh [options] <project-path> <handoff-file>
#        fork-sandbox.sh [options] --no-repo <handoff-file>
#        fork-sandbox.sh configure [--remove] [--all] [--dry-run]
#
# `configure` discovers per-machine config already present on this host --
# an OPENROUTER_API_KEY in the environment, a local model endpoint, a
# kubectl context -- and installs the pieces you pick into
# ~/.config/fork-sandbox/{pi,model,k8s}.env, the files documented below and
# in docs/configure.md. `--remove` runs the same picker against what is
# currently set, to take keys back out. See docs/configure.md for the full
# picture, including how to add a new discoverer.
#
# A local run launches inside its own transient systemd scope when
# `systemd-run --user --scope` is usable on this host, with OOMPolicy=continue
# -- so a tool inside the sandbox that gets OOM-killed takes down only
# itself, not the runner. `limits.env`'s RUN_MEMORY_MAX (a systemd size, e.g.
# 8G or 60%) additionally caps the whole run's memory; RUN_SCOPE=off disables
# the scope outright. Falls back to today's plain launch, silently, wherever
# systemd-run or a user manager is missing (macOS, most containers). See
# docs/configure.md. The scope only ever covers this process tree -- under
# FORK_SANDBOX_BACKEND=container the agent and its tools run in a docker
# daemon's own cgroups, which neither OOMPolicy=continue nor MemoryMax
# reaches.
#
# --no-repo:             run with no project at all, for a task that only
#                        reads attached files (frames to inspect, a log to
#                        triage) and has nothing to commit. The positional
#                        arguments are the handoff alone; a project path as
#                        well is a usage error. The session gets a fresh,
#                        empty git work dir at <run dir>/work in place of the
#                        clone. Nothing is fetched back: there is no branch,
#                        the summary says so, and whatever the session wrote
#                        there is discarded with the run dir. The run is
#                        still logged, with origin_repo null and no_repo true.
#                        The project-root check is skipped because no project
#                        is handed over; every other input keeps its check
#                        (the handoff and --attach-dir / --thread-dir stay
#                        under the scratch root, --sandbox-args stays
#                        refused). Refused, before anything is created:
#                        --branch, --checkout, --review-only, --review-loop,
#                        --maintainer-loop, --preset, --pipeline, --k8s,
#                        --review-base, --clone-dir, --cover-only,
#                        --finalize-script, and --resume. --harness, --model,
#                        --network sealed, --attach-dir, --task-meta, --wait
#                        and --refresh-at work as usual.
# --branch <name>:       branch the session commits on. Defaults to a
#                        timestamped name.
# --checkout <ref>:      start the branch at <ref> instead of the repo's HEAD.
#                        The ref is resolved in YOUR repo, so anything it can
#                        name works, including a commit under a private ref
#                        namespace such as a fetched pull request head. That
#                        commit also becomes the base the session's work is
#                        measured against, so a session that commits nothing
#                        still leaves the repo unchanged.
# --review-only:         deprecated: a bare-flag alias for a read-only
#                        --pipeline r<model> (docs/presets.md) -- review an
#                        existing branch once, without a coding or fix leg.
#                        Requires --checkout; use --review-base to choose
#                        the start of the review range. Over a preset,
#                        drops its code step and runs its review and
#                        maintain steps once each -- the same as a
#                        read-only pipeline.
# --review-base <ref>:   commit the review range starts from. Defaults to the
#                        origin repo's merge-base of --checkout and HEAD.
# --model <model>:       model or model alias for the session (e.g. fable,
#                        opus, sonnet, or a name from aliases.conf).
#                        Required with --harness pi, where it names an
#                        OpenRouter model such as moonshotai/kimi-k3 --
#                        except with --network sealed, which asks the
#                        endpoint what it serves, and a --k8s run, where
#                        the pod discovers its model: fork-sandbox-k8s.sh's
#                        own install-mode-aware validation is the one
#                        authority (it resolves the endpoint from
#                        --endpoint, K8S_DEFAULT_ENDPOINT in k8s.env, or
#                        the single registered endpoint, and refuses a
#                        model-less run on a legacy install with its own
#                        message).
#                        Optional with --harness codex, which passes it to
#                        `codex exec --model`.
#                        Required with --harness agy: hydrogen, neon or
#                        carbon, or a slug from `agy models`.
# --model-unchecked:     send the selected model verbatim, without alias
#                        resolution or validation. Useful before a new model
#                        reaches a harness's local cache. Requires a model.
#                        Governs --review-model too, when both are given.
# --harness <name>[/<model>]:
#                        claude (the default), pi, codex or agy (the
#                        Antigravity CLI, local runs only; see docs/agy.md).
#                        A model may
#                        follow the first slash, so a displayed harness/model
#                        value can be pasted back in. Claude model names are
#                        passed to its CLI, which resolves
#                        opus/sonnet/haiku/fable itself; pi model ids are also
#                        passed through because neither has a local model list.
#                        See below.
# --network <pinned|sealed>:
#                        pinned (the default) reaches the model provider over
#                        the ordinary internet. sealed drops all network
#                        access for the implement leg and requires a
#                        self-hosted endpoint, which today only --harness pi
#                        can talk to -- or, for --harness agy, the per-run
#                        Gemini key proxy, bridged in as the sandbox's only
#                        way out (docs/agy.md). claude and codex are refused
#                        with sealed. Chosen independently of --harness: it
#                        is a separate flag, not derived from the harness
#                        name.
# --model-endpoint <url>:
#                        the self-hosted endpoint a sealed pi run talks to,
#                        replacing MODEL_ENDPOINT in model.env for this run
#                        only (model.env's other keys still apply). Every
#                        leg gets it as agent-sandboxed's --endpoint, and
#                        summary.json and the run log record it as
#                        model_endpoint. Unlike --endpoint, which names a
#                        --k8s proxy entry, it takes a URL (http://, with
#                        a host: the sealed bridge cannot carry https),
#                        and only on a local run
#                        whose every seat is pi with --network sealed;
#                        anything else is refused before anything is
#                        created.
# --dry-run:            resolve and print the harness and model, then exit
#                        without creating a clone, run directory or session.
# --claude-args "...":   extra arguments passed verbatim to the claude CLI
# --effort <level>:      the coding leg's --effort: low, medium, high, xhigh
#                        or max. With --harness claude it is the claude
#                        CLI's (and, unlike --claude-args, --k8s carries
#                        it); with --harness agy it is agy's own --effort,
#                        which agy may refuse for a tier that lacks the
#                        level (docs/agy.md). Refused for pi and codex.
#                        With --pipeline/--preset it is the effort of
#                        EVERY code and plan segment, and of the fix legs
#                        that ride a code seat, on the local and --k8s
#                        paths alike, replacing any --effort the seat's
#                        own claude-args/agy-args carried; review and
#                        maintain segments keep their own (an inline
#                        spec's high). Refused, naming the segment, when a
#                        code or plan segment sits on pi or codex, when
#                        one agent both codes and reviews, or when the
#                        pipeline has no coding seat.
# --pi-args "...":       extra arguments passed verbatim to pi, e.g.
#                        "--thinking low". Only with --harness pi, the
#                        harness that starts pi.
# --codex-args "...":    extra arguments passed verbatim to `codex exec`,
#                        e.g. '-c model_reasoning_effort="high"'. Only with
#                        --harness codex, the harness that starts codex.
# --review-loop <N>:     after the session ends, review its commits in a fresh
#                        session and let a third one fix what the review
#                        found, up to N times. N must be a positive integer.
#                        See "The review loop" below.
# --review-model <model>:
#                        use this model for review legs. Fix legs continue to
#                        use --model. Requires --review-loop. Resolved and
#                        validated the same way as --model, against the same
#                        harness (or against --review-harness, when given).
# --review-harness <name>[/<model>]:
#                        use this harness for review legs -- claude, pi
#                        or codex, with the same combined
#                        harness/model form --harness takes. Fix legs
#                        continue to use --harness. Requires --review-loop.
#                        A model given both here and via --review-model
#                        conflicts, same as --harness/--model. A sealed
#                        implement leg with a networked
#                        --review-harness warns and proceeds: the implement
#                        leg stays sealed, but the review leg is a separate,
#                        networked sandbox that sends the clone's contents
#                        to that harness's model provider -- a tradeoff left
#                        to the caller's judgement. The reverse -- a
#                        sealed review leg reviewing a networked
#                        implement harness -- is fine and silent. On
#                        --k8s, refused with --harness pi; with --harness
#                        claude, any review harness but pi turns the run
#                        into a composed pipeline (see "--k8s --harness
#                        claude" under --k8s).
# --maintainer-loop <N>:
#                        after the review loop -- or after the session,
#                        when there is no --review-loop -- an OUTER pass:
#                        a MAINTAINER leg reviews the branch the way a
#                        maintainer would (when the inner review already
#                        read the diff line by line it reads the surrounding
#                        code instead, building on the review's final
#                        verdict, which the runner appends to its prompt;
#                        without --review-loop it is the branch's only
#                        review, so the prompt tells it to read the diff
#                        close as well), and a fix leg on the implement
#                        harness addresses its findings, up to N times. N must be a
#                        positive integer. Fix legs never re-enter the
#                        review loop. Requires a named model -- see
#                        --maintainer-model. When this is the pipeline's
#                        last tier and it approves, a tidy-history leg
#                        runs right after it, on this same seat, and
#                        rewrites the branch's commits into logical ones.
#                        See "The maintainer loop" and "The tidy leg"
#                        below.
# --maintainer-model <model>:
#                        the model the maintainer legs run on. Required by
#                        --maintainer-loop, which has no default to fall
#                        back on: the maintainer's verdict is the run's
#                        last word, so it must come from a model you named.
#                        Resolved and validated the same way as --model,
#                        against --maintainer-harness when given.
# --maintainer-harness <name>[/<model>]:
#                        the harness the maintainer legs run on -- claude,
#                        pi or codex, in the same combined
#                        harness/model form --harness takes. Defaults to
#                        --harness. Requires --maintainer-loop. A model
#                        given both here and via --maintainer-model
#                        conflicts, same as --harness/--model. A sealed
#                        implement leg with a networked --maintainer-harness
#                        warns and proceeds, the same tradeoff as
#                        --review-harness. Refused with --review-only,
#                        and on --k8s with --harness pi; with --k8s
#                        --harness claude, --maintainer-loop turns the
#                        run into a composed pipeline (see "--k8s
#                        --harness claude" under --k8s).
# --preset <name>:       load agents and a pipeline from
#                        ~/.config/fork-sandbox/presets/<name>.yaml and apply
#                        them as this run's launch configuration: which agent
#                        codes, and the review/maintain loops that re-run it,
#                        with their caps. A loop may seat a fix agent of its
#                        own (fix_agent), and a coding agent may declare
#                        repeat: N to run every coding leg as N passes --
#                        both are preset-only, with no flag equivalent. An
#                        agent's own claude-args/pi-args/codex-args key
#                        reaches every leg that agent sits, in a composed or
#                        a legacy-shaped pipeline alike. A preset value passes
#                        exactly the validation the equivalent flag would,
#                        and an explicit flag overrides its preset
#                        counterpart -- except against a composed
#                        (non-legacy-shaped) pipeline, which has no single
#                        review/maintain seat, or code seat past the first,
#                        for a flag to override: there,
#                        --model/--harness/--review-*/--maintainer-*/
#                        --claude-args/--pi-args/--codex-args are
#                        refused outright instead -- give the agent its own
#                        key in the preset. The run engine walks an
#                        arbitrary step list, so a composed pipeline runs
#                        exactly as authored, locally and on --k8s (one
#                        walker in one pod). On --k8s a legacy-shaped
#                        pipeline (one code step, then at most one review
#                        step, then at most one maintain step, in that
#                        order) with no maintain step, no codex seat, no
#                        review step on a harness other than pi, and no
#                        --review-brief, --wake-reply or --finalize-script
#                        still takes the single-leg cluster path, whose pod
#                        review loop runs pi only. Needs PyYAML.
#                        See docs/presets.md for the file format.
# --pipeline <spec>:     a preset written inline, in the composition-name
#                        grammar: -joined <stage><model>[<harness>][<N>]
#                        segments, stage c/r/m in any order, e.g.
#                        csonnet2-rsol2-mopus2. Each model runs on its
#                        native harness; N defaults to 1. It compiles to a
#                        preset and runs exactly as --preset would, fix legs
#                        riding the last code seat. Refused with --preset, which
#                        falls back to this when no preset file has the
#                        name. With no c stage it is read-only: any number of
#                        r and m stages, e.g. ropus, rsonnet-mopus or
#                        ropus-mopus-ropus, review --checkout once per
#                        leg, each building on every earlier verdict.
#                        Every r and m seat runs at high reasoning effort
#                        (claude and agy --effort high, codex -c
#                        model_reasoning_effort=high); c and p seats get
#                        --effort's level when it is given, the CLI default
#                        otherwise. See docs/presets.md.
# --task-meta '<json>':  one JSON object of orchestrator-supplied task
#                        metadata -- kind, difficulty, size,
#                        prompt_template_id, stage -- stored beside the run
#                        and folded into the run-log record. See
#                        sandbox-run-log.py's header for the recommended
#                        fields.
# FORK_SANDBOX_RUN_SOURCE=<token>:
#                        environment variable read at launch time: the
#                        run's provenance declaration. When set and
#                        non-empty it is validated against ^[a-z][a-z0-9-]{0,31}$
#                        -- a token, not free text: it ends up in the durable
#                        run log, so anything else is refused before the run
#                        is created -- and written to <run-dir>/run-source,
#                        where sandbox-run-log.py picks it up as the
#                        record's `source` field. The value `test` is how a
#                        test suite keeps its fixture runs out of the
#                        operator's performance stats: `list` and `stats`
#                        omit such runs by default, and
#                        `--include-tests` shows them. Unset or empty means
#                        the record carries the default source, and the
#                        run directory carries no file at all.
# --sandbox-args "...":  extra arguments passed to claude-sandboxed itself.
#                        Only --unpin-egress is accepted. Refused outright
#                        with --network sealed, which has no egress to
#                        unpin.
# --claude-credentials <path>:
#                        read this file instead of
#                        $HOME/.claude/.credentials.json (or, on macOS, the
#                        login Keychain) for a --harness claude leg. Beats
#                        CLAUDE_CREDENTIALS in claude.env and the
#                        pool/hook balancer (see docs/credential-balancing.md)
#                        when set. With --k8s, resolved here and forwarded
#                        to fork-sandbox-k8s.sh run as its own
#                        --claude-credentials, rather than refused.
# --context-ro <dir>:    bind <dir> read-only into the sandbox as gathered
#                        context. The directory must live under
#                        /var/tmp/claude-scratch/forks/ — a staging path a
#                        host-side script created on purpose — never an
#                        arbitrary host path.
# --context-secret <name>:
#                        with --k8s, mount the Kubernetes Secret <name>
#                        read-only at /work/context in the pod, one file per
#                        key -- for a credential the task depends on. The
#                        Secret must carry the label fork-sandbox/context=true
#                        and must not carry fork-sandbox/branch; the name and
#                        labels are checked by fork-sandbox-k8s.sh submit.
#                        Refused without --k8s (a local sandbox has no
#                        Secrets) and together with --context-ro. See
#                        "Getting a Secret in" in docs/kubernetes-runs.md.
# --fixtures <dir>:      bind an existing fixture staging directory under
#                        /var/tmp/claude-scratch/fixtures/ read-only at /fixtures
#                        inside a local run, and set
#                        FORK_SANDBOX_FIXTURE_DIR=/fixtures there. This is a
#                        purpose-scoped staging path, not a general bind or
#                        environment passthrough. Refused with --k8s.
# --attach-dir <dir>:    bind an existing directory read-only at
#                        /attachments inside a local run. The directory
#                        must live under /var/tmp/claude-scratch/ (or the
#                        /tmp/claude-scratch compat path) — the same
#                        whole-scratch-root boundary as --session-state
#                        and --clone-dir below, not the narrower forks/
#                        or fixtures/ prefix --context-ro and --fixtures
#                        enforce — never an arbitrary host path, but wide
#                        enough to reach another run's clone or the rest
#                        of the mail store. The postmaster uses this to
#                        hand a wake its thread's own attachments
#                        directory under the mail store. With --k8s,
#                        forwarded to fork-sandbox-k8s.sh, which presents
#                        the same content at the same /attachments path
#                        inside the pod — see docs/kubernetes-runs.md.
# --thread-dir <dir>:    bind an existing rendered mail-thread directory
#                        read-only at /thread inside a local run. The
#                        directory must live under /var/tmp/claude-scratch/
#                        (or the /tmp/claude-scratch compat path), never an
#                        arbitrary host path. With --k8s, forwarded to
#                        fork-sandbox-k8s.sh, which presents the same
#                        content at the same /thread path inside the pod —
#                        see docs/kubernetes-runs.md.
# --session-state <dir>: bind <dir> read-WRITE into the sandbox at the
#                        harness's own session store — sandbox HOME's
#                        ~/.claude/projects for claude, ~/.codex/sessions for
#                        codex, an operator-chosen ~/.pi/sessions-shaped path
#                        for pi — so that store survives the run instead of
#                        dying with the per-run state dir. Which harnesses
#                        accept this, and where it binds, comes from
#                        fs_harness_session_caps's capability table, not a
#                        harness-name check here. Created if missing. Refused
#                        if it exists as a symlink, or if it resolves outside
#                        /var/tmp/claude-scratch/ (or the /tmp/claude-scratch
#                        compat path, the same two roots a handoff may live
#                        under) — the directory is writable from inside an
#                        unattended session, so where it may point is a
#                        security boundary. Refused on a harness with no
#                        session-resume capability. Accepted with --k8s,
#                        forwarded to fork-sandbox-k8s.sh, which pushes the
#                        bound directory into the pod and pulls it back at
#                        collect time -- see "Cluster seats" in
#                        docs/agent-mail.md.
#                        Against a preset, "the coding leg" below means the
#                        pipeline's own first code step -- the same leg (and
#                        its --refresh-at continuations) a legacy-shaped
#                        preset's code seat already resumes. Refused, by
#                        name, when that step is not step 1, when its seat
#                        is not claude (a composed step's seat has no
#                        transcript store), or when the pipeline has no
#                        code step at all.
#                        A sealed pi run (--harness pi --network sealed, and
#                        its pi-local alias) dispatches through
#                        agent-sandboxed rather than execing pi directly, but
#                        is not refused: agent-sandboxed's own
#                        --session-dir/--session-id bind the store into the
#                        sandbox and point pi at it there, the same as every
#                        other resumable harness. It exists so a
#                        caller that wakes the same agent repeatedly — the
#                        postmaster, on one mail thread — can hand the next
#                        wake the previous one's session. The CODING legs
#                        alone are bound: a review, fix or maintainer leg is
#                        a different conversation, and on a "discover"
#                        harness (claude, codex) its transcript in the store
#                        would be the newest one there, which is the one
#                        summary.json reports as this run's session_id.
#                        --refresh-at continuations are the same conversation
#                        continued, so they do write there -- but they are
#                        never RESUMED, whatever --resume-session says: a
#                        continuation exists to drop the context it
#                        inherited, and resuming it would hand that context
#                        straight back.
#                        summary.json gains two keys on such a run, and only
#                        on such a run: `session_state`, the directory, and
#                        `session_id`. For a "discover" harness, session_id
#                        is the stem of the newest transcript (claude) or the
#                        uuid suffix of the newest rollout filename (codex)
#                        in the store at run end (null if it stayed empty) —
#                        a documented newest-by-mtime heuristic, since
#                        neither CLI records which transcript was this run's.
#                        For a "given" harness (pi), session_id is simply
#                        --session-id echoed back.
#                        Note that with this flag the sandbox's claude
#                        transcripts no longer land in the work dir's
#                        claude-session/: the bind is namespace-local, so the
#                        per-run state dir the rescue copies from is an empty
#                        mountpoint. <dir> is the durable copy instead.
# --resume-session <id>: resume the session <id> instead of starting a fresh
#                        one, with this run's handoff delivered as the new
#                        prompt. The FIRST coding leg only: a --refresh-at
#                        continuation of it starts fresh by design, and no
#                        review, fix or maintainer leg is resumed at all.
#                        Requires --session-state, which is where the
#                        transcript is read from; only harnesses whose
#                        capability table entry says the id is "discovered"
#                        (claude, codex) — a harness whose id is "given"
#                        instead (pi) uses --session-id below. <id> must
#                        match ^[0-9a-f][0-9a-f-]{7,63}$ — it is a transcript
#                        filename stem, so anything with a slash, a dot or a
#                        leading hyphen is refused. Resume is a continuity and
#                        cost optimization, never a correctness guarantee: if
#                        the session is unknown or its transcript is
#                        unreadable, the coding leg retries once as a fresh
#                        session and the run continues -- inside
#                        claude-sandboxed itself for claude, or here in the
#                        runner for codex, which runs through claude-sandboxed's
#                        --exec mode and so cannot use that wrapper's own
#                        --session-state-gated retry.
#                        Nothing but the transcript crosses over, so the
#                        coding leg's prompt gains a "This session is a
#                        continuation" section naming what did not: the
#                        clone, inbox and outbox are at new absolute paths,
#                        the branch is new and starts at the clone's HEAD,
#                        and commits the resumed conversation remembers
#                        making are reachable only through a
#                        remote-tracking ref, not from HEAD. --clone-dir
#                        below changes this: a reused clone keeps its
#                        earlier commits on the new branch's own history.
#                        (--resume-session applies only to "discover"
#                        harnesses; --clone-dir is not harness-restricted at
#                        all, so a codex seat's later wakes without it, or a
#                        pi seat's always, get a "This workspace is not new"
#                        section saying so instead, with no session to
#                        resume at all.)
# --session-id <id>:     supply the session id for a "given" harness (pi)
#                        instead of discovering one at run end: pi's
#                        --session-id creates the session if it does not
#                        already exist, so passing the same id on every wake
#                        makes resume implicit — there is nothing to
#                        discover. Requires --session-state. Refused on a
#                        harness whose id is "discovered" instead (claude,
#                        codex; use --resume-session there) or with no
#                        session-resume capability. Accepted with --k8s, same
#                        as --session-state above.
#                        Accepted with --harness pi --network sealed (and its
#                        pi-local alias), same as --session-state above:
#                        agent-sandboxed's own --session-dir/--session-id
#                        wiring carries it through.
#                        <id> must match ^[0-9a-f][0-9a-f-]{7,63}$, the same
#                        shape --resume-session requires, since it is used as
#                        a directory/filename component inside the bound
#                        store.
# --clone-dir <dir>:     persist the clone in <dir> instead of a throwaway
#                        one under the run dir, so a caller that runs this
#                        script again with the same <dir> continues from the
#                        earlier run's own work instead of starting over.
#                        Validated exactly as --session-state (refused as a
#                        symlink, or if it resolves outside
#                        /var/tmp/claude-scratch/ or the /tmp/claude-scratch
#                        compat path, or if it exists as something other than
#                        a directory) — unlike --session-state, not
#                        restricted to harnesses with a session-resume
#                        capability: every harness gets a clone, so
#                        persisting it is useful on every harness. Refused
#                        with --k8s, whose pod filesystem dies with the Job
#                        and leaves nothing for a later wake to reuse.
#                        On first use (<dir> absent, or empty of a git
#                        repository) this behaves exactly like the no-flag
#                        path: a fresh clone, at <dir> itself rather than
#                        nested under the project's basename. On reuse (<dir>
#                        already a git repository) the clone step is skipped
#                        entirely: the existing clone fetches from its origin
#                        remote, and the new branch starts at the clone's own
#                        current HEAD -- the previous run's branch tip --
#                        falling back to the freshly-resolved origin ref only
#                        when that HEAD cannot be read (an empty repository
#                        with no commits at all), or when --checkout names a
#                        ref: --checkout always pins the start point, on a
#                        reused clone exactly as on a fresh one, rather than
#                        letting the clone's own history override the ref
#                        that was asked for. <dir> naming a directory that
#                        exists but is not a git repository is a hard error.
#                        A reused <dir>'s per-run services run only if its
#                        contract still matches a trusted commit (see
#                        docs/sandbox-services.md).
#                        The per-run fetch-back to the origin repo, below, is
#                        unchanged either way -- every run still pushes its
#                        branch home regardless of where its clone lives.
#                        Commit accounting and the review/maintainer loops'
#                        no-progress guards measure against wherever THIS
#                        run's branch actually started, not against the
#                        origin ref resolved before reuse was known. <dir> is
#                        locked (flock, at <dir>/.git/fork-sandbox-lock, so a
#                        leg's own git operations cannot disturb it) for the
#                        life of the run, taken before any git operation
#                        touches a reused <dir>: a second run given the same
#                        <dir> while the first is still going refuses to
#                        start rather than risk two writers corrupting one
#                        git repository.
# --keep-session:        leave the tmux session open on a shell when the run
#                        ends, instead of letting it close. Ignored with
#                        --foreground, which has no tmux session.
# --foreground:          run here in the foreground instead of a detached
#                        tmux session. Blocks until the session ends.
# --wait:                after the ordinary launch output, stream
#                        fork-sandbox-status.sh --monitor-terminal against
#                        this run's own dir and block until it reaches a
#                        terminal state, then exit with the run's own
#                        outcome: its own exit code (0, or 1-255) when
#                        exit-code was written, 125 when the outcome is
#                        unknowable (the run dir is gone, the runner was
#                        abandoned, it never started, or the watcher itself
#                        failed before certifying a terminal state -- the
#                        printed line says which), and 124 only with
#                        --wait-timeout below, once it expires. Refused
#                        with --k8s (v1 is local runs only) and with
#                        --foreground (which already blocks).
# --wait-timeout <secs>: with --wait, give up waiting after <secs> and exit
#                        124. The run itself is left running, untouched --
#                        stop it with fork-sandbox stop, or re-arm
#                        fork-sandbox-status.sh --monitor-terminal by hand.
#                        Requires --wait.
# --no-services:         skip the per-run services a repo opts into with
#                        .agents/sandbox-services/ (see below), even when it
#                        has them.
# --require-services:    abort a local run before its first agent leg if
#                        per-run services are unavailable or fail to start.
#                        Refused with --no-services and --k8s.
# --services-trust-ref <ref>:
#                        honor the services hook only if the checked-out ref
#                        did not change the sandbox-services contract relative to
#                        <ref>. A services hook is host-side code, so a
#                        review of an untrusted ref (a pull request head)
#                        passes the trusted base here, and a hook the ref
#                        modified is not run.
# --services-env KEY=VAL:
#                        pass KEY=VAL to the services hook's `up` and `down`
#                        only -- never to the sandbox. Repeatable. KEY must be
#                        named in SERVICES_ENV_ALLOW (space-separated) in
#                        ~/.config/fork-sandbox/services.env; no allowlist
#                        refuses every key, and PATH, LD_* and similar are
#                        refused even if listed. It beats an inherited
#                        variable of the same name. Ignored, with a warning,
#                        when the run has no services. See
#                        docs/sandbox-services.md.
# --prompts-dir <dir>:   overlay model-specific prompt fragments from <dir>
#                        onto the generated prompt for this run only. <dir>
#                        must exist. See docs/prompt-overlays.md.
# --refresh-at <fraction|tokens>:
#                        nudge a session to hand off to a fresh one when its
#                        context fills up, so a long run degrades into a new
#                        session instead of into compaction. Default 0.5 (half
#                        the model's context window); 0 disables it. A value
#                        above 1 is an absolute token count instead of a
#                        fraction. Each leg is actually nudged at
#                        max(T, min(B + T, CEILING)), B being that leg's OWN
#                        starting usage — see "A run that refreshes itself"
#                        below for why. A leg that hands off without moving
#                        the branch or writing to its outbox ends the chain
#                        as "stalled" rather than forking another leg from
#                        it (the first leg is exempt). A brief that already eats a large share of
#                        the threshold on its own is warned about at launch.
#                        claude only for now. Refused with any other
#                        --harness. Works with --k8s too, with the same
#                        default, resolved by fork-sandbox-k8s.sh submit.
# --refresh-max <n>:     how many continuation legs may follow the first
#                        before the run gives up and moves on to the review
#                        loop anyway. Default 6. Requires --refresh-at (which
#                        is on by default), so it inherits the same harness
#                        restriction. Forwarded as given with --k8s.
# --tidy-timeout <secs>: the tidy-history leg's own wall-clock limit, PER
#                        ATTEMPT (see "The tidy leg" below) -- an attempt
#                        still running when this elapses is killed and the
#                        rewrite discarded, the approved history published
#                        unchanged, same as any other tidy failure; a
#                        retried attempt gets this same limit again, fresh.
#                        Default FS_TIDY_TIMEOUT_SECS (30 minutes). A run
#                        with no maintain step, or whose maintain step
#                        never becomes eligible for a tidy leg, ignores
#                        this harmlessly -- which is also what a
#                        single-leg --k8s run does with it, since that path
#                        has no maintainer tier (and so no tidy leg) to
#                        attach to at all. A composed --k8s run carries it.
# --review-brief <file>: the caller's own instructions for every leg after
#                        the code leg, appended to every review, maintain
#                        and fix leg's prompt under "Caller's instructions
#                        for every leg after the code leg".
#                        Staged into the run dir as review-brief.md, so it
#                        reaches a --k8s run too (there it needs --pipeline
#                        or --preset, and the run takes the composed
#                        path). Refused on a run with no review or maintain
#                        step, and when the file is missing, empty or over
#                        64 KiB. Never shown to code, plan or tidy legs.
# --wake-reply:          this run is a postmaster mail wake whose reply the
#                        postmaster harvests from the outbox (mail-*.md)
#                        after the last leg. Every leg that may commit (the
#                        code leg, its --refresh-at continuations and every
#                        fix leg) is told the reply file's path and that a
#                        leg that commits must leave it describing the
#                        branch as that leg ends it. Review, maintain, plan
#                        and tidy legs are not. Refused on a run with no
#                        review or maintain step; on --k8s it needs
#                        --pipeline/--preset and takes the composed path.
# --finalize-script <file>: a history step run once after the pipeline's
#                        last leg (after every review/fix loop), in the
#                        sandbox (locally) or the leg container (--k8s),
#                        cwd the clone, on the run's branch. Skipped when
#                        the branch has no commits above the run's base.
#                        Env: FS_FINALIZE_BASE (the run's base sha),
#                        FS_FINALIZE_FLOOR (--finalize-floor, else the
#                        base), FS_FINALIZE_REPLY (the first mail-*.md in
#                        the outbox, empty when none). The script may
#                        rewrite history above the floor and edit the
#                        reply; the runner, not the script, then checks the
#                        branch's tree is byte-identical and its head still
#                        descends from the floor. A nonzero exit, a timeout
#                        (FS_FINALIZE_TIMEOUT_SECS, 300 s) or either
#                        violation fails the run with the branch reset to
#                        its pre-finalize head; summary.json's `finalize`
#                        and progress.json's trailing `finalize` step record
#                        the outcome. Code and fix legs are told a finalize
#                        step will fold their `fixup!` commits. Refused
#                        without a --pipeline/--preset code step, on a
#                        read-only run, and for a missing, empty or over-
#                        64 KiB file.
# --finalize-floor <sha>: the commit the finalized head must descend from
#                        instead of the base (it must be the base or an
#                        ancestor of it, else finalize fails with
#                        floor-not-ancestor and the script never runs). A
#                        full 40- or 64-hex sha; needs --finalize-script.
# --cover-only <base>:   a postmaster's cover-only retry of a wake whose
#                        finalize refused the reply (script exit 2): the
#                        branch at --checkout is reviewed and final, and the
#                        one code leg may change nothing but the reply in
#                        the outbox. <base> (a full 40- or 64-hex sha, an
#                        ancestor of the checkout) is the run's base, so
#                        FS_FINALIZE_BASE and the "no commits above the base"
#                        rule read the held wake's original base, not the
#                        held head. Before the leg, the runner resets the
#                        clone to the checkout and removes untracked,
#                        non-ignored files (git clean -fd, never -x), so
#                        leftovers in a reused --clone-dir do not count
#                        against it. After the leg, the runner fails the run
#                        (exit 1, finalize skipped, detail "cover-only: ...")
#                        if HEAD moved or the clone's tree has any change,
#                        so the retry cannot change reviewed code; otherwise
#                        finalize runs as on any run. Needs --checkout,
#                        --finalize-script and a pipeline of exactly one code
#                        step; refused with --wake-reply, --review-brief and
#                        --review-only. The code leg is told the rule in
#                        place of the usual commit instructions.
# --kit-skill <name>:    bind one more skill from $HOME/.claude/skills/<name>
#                        into every seat of this run, read-only, on top of
#                        the machine's agent kit (AGENT_KIT_SKILLS in
#                        $config_dir/kit.env, names separated by spaces
#                        and/or commas). Repeatable, and additive: the
#                        machine list comes first, then these in the order
#                        given. Repeats are dropped, and so are the review
#                        kit's own two skills, which are always bound. A
#                        name that does not resolve to a directory holding
#                        SKILL.md is a launch error, before anything is
#                        created. A skill must be self-contained: symlinks
#                        that point outside its directory dangle in the
#                        sandbox. pi legs are also handed --skill for each.
#                        Refused with --k8s, which ships no extra skills; a
#                        machine kit with --k8s prints a NOTICE and goes on.
# --k8s:                 submit this run as a Kubernetes Job instead of a
#                        local sandbox, by exec'ing fork-sandbox-k8s.sh run
#                        with the arguments below. Defaults --harness to pi;
#                        --harness claude is also accepted, talking through
#                        a per-run proxy that swaps in the operator's own
#                        token. Composed codex seats use their own per-run
#                        proxy, and --harness codex [--model M] runs as a
#                        one-step composed run (one codex code step), the
#                        same run --pipeline would build. --harness claude
#                        with a --review-loop on any review harness but pi,
#                        or with --maintainer-loop, runs as a composed run
#                        too (preset k8s-harness-claude): a claude code
#                        step, then a review step on --review-harness
#                        (default the implement harness) and
#                        --review-model (default --model when no
#                        --review-harness is named), then a maintain step
#                        on --maintainer-harness/--maintainer-model, each
#                        loop's fix legs on the code seat, --effort on the
#                        code seat. There --pi-args, --refresh-at and
#                        --refresh-max are refused by name. A --harness
#                        claude run with a pi review loop and no maintainer
#                        loop keeps the single-leg path. Most other
#                        flags describe LOCAL sandbox machinery this run
#                        never touches and are refused by name rather than
#                        silently dropped -- see
#                        "Kubernetes runs" below.
# --timeout <seconds>:   with --k8s, how long to wait for the agent before
#                        giving up (passed to fork-sandbox-k8s.sh run).
#                        Refused without --k8s.
# --keep:                with --k8s, leave the Job and pod in place after a
#                        successful fetch instead of removing them (passed
#                        to fork-sandbox-k8s.sh run). Refused without --k8s.
# --outbox-dir <path>:   with --k8s, where to land the pod's /work/outbox
#                        after the agent finishes (passed to
#                        fork-sandbox-k8s.sh run). Defaults to
#                        /var/tmp/claude-scratch/forks/k8s-<safe-branch>/outbox.
#                        Refused without --k8s.
# --endpoint <name>:     with --k8s, which named K8S_PROXY_ENDPOINTS entry
#                        the pod talks to (passed to fork-sandbox-k8s.sh
#                        run, which resolves it against the registered
#                        endpoints). A preset's code seat may carry an
#                        endpoint key: an explicit --endpoint overrides it,
#                        but a --harness override does NOT drop it -- unlike
#                        the seat's other keys, it names the run's cluster,
#                        not the agent. It also overrides the site default,
#                        K8S_DEFAULT_ENDPOINT in k8s.env, which fork-
#                        sandbox-k8s.sh applies when no endpoint is named
#                        here. A model-less --k8s run of pi is legal on an
#                        endpoints install with or without it: the pod
#                        discovers its model, and fork-sandbox-k8s.sh's own
#                        install-mode-aware validation decides (it refuses
#                        the combination on a legacy install); --harness
#                        claude keeps the --model requirement either way.
#                        Refused without --k8s.
# --image <ref>:         with --k8s, the pod image for THIS run only,
#                        overriding both K8S_PROJECT_IMAGES's entry for this
#                        project and K8S_IMAGE in k8s.env (passed to fork-
#                        sandbox-k8s.sh run, which resolves the precedence
#                        and enforces the fully-qualified-ref rule). Refused
#                        without --k8s.
# --allow-namespace <ns[:port]>:
#                        with --k8s, widen this run's own agent egress to
#                        an extra namespace, on top of (never instead of)
#                        the machine-wide K8S_AGENT_ALLOW_NS default.
#                        Repeatable. Requires at least one --reach-probe.
#                        Refused without --k8s. See "Per-run namespace
#                        grants" in docs/kubernetes-runs.md.
# --reach-probe <host:port>:
#                        with --k8s, a namespace this run's own
#                        --allow-namespace granted that the egress gate
#                        must confirm is reachable before the run starts.
#                        Repeatable, required whenever --allow-namespace is
#                        given, refused without it. Refused without --k8s.
# --host-alias <ip>=<host>[,<host>...]:
#                        with --k8s, one entry in the agent pod's
#                        spec.hostAliases, so each host resolves to <ip>
#                        inside the pod. Repeatable. Refused without --k8s.
# --agent-resources cpu=<qty>[,memory=<qty>]:
#                        with --k8s, this run's cpu and/or memory for the
#                        container that runs the legs, each value set as both
#                        the request and the limit. Not repeatable (checked by
#                        fork-sandbox-k8s.sh). Refused without --k8s.
# --extra-ref <name>=<sha>:
#                        with --k8s, push one more commit into the pod as a
#                        branch named <name> beside the run's own branch, in
#                        the same push; the pod gets it as a local branch
#                        (never checked out, never fetched back). Repeatable.
#                        Passed straight to fork-sandbox-k8s.sh, which
#                        validates the name and the sha (see its --extra-ref
#                        paragraph). The postmaster uses it to hand a review
#                        thread's author seat the human's pushed commit as
#                        `upstream` (docs/agent-mail.md, "Upstream moved");
#                        no preset key sets it. Refused without --k8s.
# --k8s-cluster <name>:  with --k8s, run on the cluster configured in
#                        ~/.config/fork-sandbox/k8s-<name>.env instead of
#                        k8s.env (exported to fork-sandbox-k8s.sh as
#                        FORK_SANDBOX_K8S_CLUSTER; see its --cluster). Every
#                        later verb on the run dir needs the same --cluster.
#                        Refused without --k8s.
# --outbox-max <size>:   raise the outbox size cap above the default 64 MiB.
#                        Takes a plain byte count or a size with a K/M/G
#                        suffix (512K, 256M, 2G). Applies to both the local
#                        path and --k8s -- there is no upper ceiling, since
#                        the operator raising it is the one accepting the
#                        extra disk cost.
# -h, --help:            print this header and exit.
#
# The run gets its own detached tmux session, not a window of yours, so
# launching one never takes your focus and never adds to your window list.
# Attach only to troubleshoot or to watch:
#
#   tmux attach -t cc-sbx-<branch>          # from a plain terminal
#   tmux switch-client -t cc-sbx-<branch>   # from inside tmux
#
# The tmux session ends when the run ends, so a session that still exists
# means the work is still going. Everything worth reading outlives it in the
# run directory, so nothing is lost when it closes. Pass --keep-session to
# hold it open on a shell instead.
#
# This needs tmux but does not need you to be inside it. Launched from a plain
# terminal it starts the tmux server itself.
#
# This is fork-task.sh --sandboxed, made unattended. The session runs
# headless — `claude --print` — so three things follow that an interactive
# session does not get:
#
#   - It needs no keypress. --dangerously-skip-permissions shows a one-time
#     acceptance dialog and records the answer under $HOME. The sandbox gives
#     every run a fresh ephemeral $HOME, so the answer is never remembered and
#     an interactive session stops on that dialog forever. Print mode never
#     shows it.
#   - It exits when the work is done, so the branch comes back on its own.
#   - Its whole event stream lands in a host-side log file. The redirection is
#     opened by this script, outside the sandbox, so the sandbox cannot see or
#     touch the log.
#
# Read the log with fork-sandbox-status.sh, which is the supported way in.
#
# A run is not sealed off once it starts. <run-dir>/inbox is bound read-only
# into the sandbox, and fork-sandbox-say.sh drops an operator addendum there —
# a course correction carrying the same authority as the handoff. On the claude
# harness a hook puts it in front of the session on its next tool call and
# refuses to let it finish while one is unread; the other harnesses are told
# to read the directory on a tool-call floor, around long commands, before
# each commit, and before their final report. So steering a run no longer
# means killing it and starting over. Each leg archives what it was shown
# into <run-dir>/inbox-delivered/leg-<N>/ the moment it ends, so a later
# leg's fresh sandbox never re-reads it; a --refresh-at continuation's
# prompt carries every archived addendum forward, and so do the review,
# maintainer, fix and repeat code legs' prompts.
#
# The review loop. --review-loop N adds a quality pass after the coding
# session: a REVIEW leg reads the commits the run just made and writes a
# verdict, and when that verdict lists problems a FIX leg is given them and
# commits the fixes. That pair repeats up to N times. Each leg is a fresh
# session of the same harness, started the same way as the main one (or with
# --review-model, or an entirely different harness and model via
# --review-harness, for review legs), with a generated prompt on stdin. A
# reviewer therefore never sits inside the
# conversation whose work it is judging — an author defends its code, a
# stranger reads it. --review-harness pushes that further: a stranger from a
# different model family entirely catches what the implement harness's own
# family is blind to. Fix legs always stay on the implement harness and
# model, whichever review flags were given -- there is no --fix-harness. The
# review leg follows the code-review-portable skill,
# which is bound into every run already, and writes its verdict to
# .git/review-verdict.md in the clone: the first line is APPROVED or FINDINGS,
# and the rest is one finding per paragraph, each citing file:line -- or,
# after APPROVED, a "Checked:" paragraph saying what the reviewer read, ran
# and failed to refute. It then ends with a five-paragraph "## Report" for
# the orchestrator; the report is shown by --result while only the verdict
# body reaches the fix leg. A verdict is data, and it reaches the fix leg the
# way every prompt does, on stdin.
#
# The loop stops on the first of four things:
#
#   approved       the review leg said APPROVED. The usual good ending.
#   findings       review-only reported findings; there is no fix leg.
#   cap            N iterations ran and the last review still had findings.
#   no-progress    a fix leg left the branch head where it found it. The same
#                  model reviews its own work here, so it can argue with
#                  itself forever; an iteration that commits nothing is the
#                  end of the argument.
#   harness-error  a leg exited non-zero, died of a model error, or left no
#                  readable verdict. Nothing is inferred from a leg that
#                  failed — neither approval nor a lack of progress. A
#                  claude leg that failed on an auth or transient provider
#                  error (a revoked OAuth token, an overloaded model) is
#                  retried, fresh, up to twice before this is declared —
#                  see fs_run_claude_leg_with_retry in fork-sandbox-runner.sh —
#                  so harness-error here means the retries, if any, are
#                  also exhausted.
#
# The loop is skipped, and says so, only when there is nothing to review: the
# branch could not be read, or its head sits at base_sha with no commits past
# it. The main leg exiting non-zero is NOT, by itself, one of those reasons —
# it used to be joined to "committed nothing" by an "or", as though the two
# were one condition, but they are not: a coding leg can fail on something
# that happens AFTER it already committed real work (its own cleanup, say),
# and that work still deserves a reviewer. The exit code is recorded in
# coding_exit_code in the loop record below, and handed to the review leg in
# its prompt, so a reviewer that runs despite it knows the branch may be an
# incomplete implementation — the same "nothing is inferred from a leg that
# failed" principle behind harness-error above, applied here to the leg that
# decides whether the loop runs at all rather than to one running inside it.
# None of this touches the RUN's own exit code, which stays whatever the main
# leg made it: reviewing a failed run does not launder it into a green one.
#
# What happened is recorded in <run-dir>/review-loop.json, per iteration,
# with each leg's exit code, head sha, cost and token usage, and it lands in
# the run log as `review_loop` — the point being to answer later, from real
# data, how many iterations are worth paying for on a given model. Each leg
# is a session at that model's price, so N=2 can cost three times a plain
# run: summary.json's total_cost_usd is the sum of all of them, while
# cost_usd goes on meaning the coding session alone. When a leg retried, its
# iteration also carries a `retries` array ({attempt, error, delay_s, leg}
# per retry, empty otherwise) and its cost sums every attempt, not just the
# last (its usage stays the last attempt's own); summary.json's own
# `leg_retries` totals every retry the whole run made, coding leg included.
# `leg` is "review", "maintainer" or "fix" -- the review/maintainer leg and
# its fix leg(s) share one iteration record, so without it two legs
# retrying in the same iteration would both write an indistinguishable
# {attempt: 1, ...}; a fix leg's own element also carries `pass` (which
# repeat this was) when the fix seat ran more than one.
#
# The legs write their own event files (events-review-N.jsonl,
# events-fix-N.jsonl); events.jsonl stays the coding session's, so --result
# and --follow keep showing the work rather than the review of it. The run
# counts as running until the last leg is done — the exit code is published
# after the loop — so a watcher gets one terminal event, at the end, with a
# summary that reflects the reviewed branch.
#
# The maintainer loop. --maintainer-loop N adds a second, OUTER review tier
# after the review loop (or after the coding session when there is no
# --review-loop): a MAINTAINER leg reviews the same commit range as a
# maintainer deciding whether the branch is ready to land. Its prompt says
# so out loud: when a --review-loop read the diff line by line first, the
# maintainer reads the surrounding code instead — the callers of what the
# change touches, the conventions the touched files follow, the invariants
# the area holds — and builds on the review's final verdict, which the
# runner appends to the prompt the way it embeds the earlier legs' addenda.
# Without --review-loop the maintainer is the branch's only review, so the
# prompt's other wording tells it to read the diff close as well. When its
# verdict lists problems, a fix leg addresses them
# — on the IMPLEMENT harness and model, exactly like a review-loop fix leg —
# and the pair repeats up to N times. A fix leg's commits are reviewed by
# the maintainer's own next iteration, never by the review loop: the inner
# loop has already ended by the time the outer one starts, and re-entering
# it would let two reviewers argue through fix legs indefinitely.
#
# The maintainer harness defaults to the implement harness, but its model
# has no default: --maintainer-loop refuses to run until --maintainer-model
# (or the combined --maintainer-harness <harness>/<model> form) names one.
# The review loop may quietly fall back to the implement model because a
# same-model review is still a fresh session; a maintainer pass that
# silently ran the implement model would judge the work as its author does,
# which is the point the tier exists to avoid. The loop records itself in
# <run-dir>/maintainer-loop.json the way review-loop.json does, and its
# cost folds into total_cost_usd the same way. Refused with --review-only
# (there is no coding leg whose branch a maintainer would review) and with
# --k8s --harness pi (the single-leg cluster path has no maintainer tier).
# With --k8s --harness claude the run is translated into a composed
# pipeline, whose shared runner seats the maintain step in the pod.
#
# The tidy leg. Coding and fix legs commit at natural points and never
# curate their own history (see history_owner and fs_emit_headless_turn_para
# in the lib) -- cleanup is this leg's job, not theirs, and it runs at most
# once per run, as the very last leg. Eligible only when this run's LAST
# pipeline step (legacy or composed) is a maintain step and that step's
# final iteration ended "approved": not a maintain step that ran earlier in
# a composed pipeline (a later step could commit on top of a rewrite), not a
# read-only run, not after a stop request, and not after findings/cap/
# harness-error. The eligible leg runs on the maintain SEAT's own harness
# and model, with the editing settings file swapped in (fs_use_editing_
# settings, the inverse of the read-only swap every review/maintain leg
# gets) -- it rewrites the branch, so it needs the commit guard. Its prompt
# (fs_emit_tidy_prompt_body) asks for one logical commit per change, no
# commit that adds code nothing calls yet, tests landing with the behavior
# they cover, and messages that describe the code, never the run's process.
# Wrapped in `timeout --kill-after=60 --tidy-timeout` seconds (default
# FS_TIDY_TIMEOUT_SECS, 30 minutes): nothing else watches this leg the way
# the review/maintainer loops watch theirs, so a leg that hangs could
# otherwise hold an already-approved branch back indefinitely. timeout's
# own new process group is what lets its TERM/KILL reach every descendant
# a sandboxed backend forks, so it keeps its default grouping rather than
# --foreground; fork-sandbox-stop.sh does not depend on this leg sharing
# the runner's own group either -- see its own comment on signaling every
# process group among the run's descendants. The bound is per attempt: a
# leg retried by fs_run_claude_leg_with_retry gets a fresh one on each
# attempt, so the worst case is this many seconds times one plus the
# retry count, not this many seconds total. Timing out is a discard, same
# as any other tidy failure below -- not a run failure.
#
# The runner, not the prompt, enforces the result: before trusting the
# rewrite, it fetches the pre-leg ("approved") and post-leg ("candidate")
# heads into host-side holding refs keyed by this run's own id
# (refs/fork-sandbox/tidy/<run-id>/...), never by branch name -- two runs
# that share a branch name, or one run relaunched after an earlier one left
# its own ref behind on a publish collision, can never read or clear each
# other's snapshots. Deleted only once this run's own publish has actually
# landed, never on a mere discard or collision, so a run whose publish lost
# a race still has its approved or verified history recoverable from the
# ref fork-sandbox-stop.sh's own summary names. It calls fs_tidy_verify (in
# the lib) against them, host-side, never inside the clone. It checks: the
# two heads' trees are byte-identical (content, modes
# included -- this leg reshapes commits, not code); the base is still an
# ancestor and the range is linear, no merge commits; and every trailer
# line (Co-Authored-By and the like) on the candidate side already appeared,
# verbatim, somewhere in the approved range -- moved to a different commit
# is fine, invented is not. (A trailer dropped from the approved range is
# not caught here.) The same rule also covers an identity-naming line (a
# key ending in "-by", or "Author"/"Committer"/"Co-Author") that LOOKS
# like a trailer but that git's own parser does not treat as one -- see
# fs_tidy_verify's own header comment for exactly when that gap opens. A
# leg that left the branch exactly as approved
# (same head) is recorded "unchanged", not "accepted": the escape hatch for
# history that already reads well. Any check that fails, a non-zero exit,
# or a leg that never produced a usable head gets the rewrite discarded:
# the clone is reset back to the approved head, best-effort, through the
# sandbox backend, but the ORIGIN branch — never the clone's own state — comes
# from publishing the approved head's holding ref by sha instead, so a backend
# that could not reset the clone never costs the approved work. Every publish
# (accepted, unchanged, or a discard's restore) is create-only against the
# origin branch, never a move of an existing ref, and treats the branch
# already sitting at exactly that sha as success rather than a collision --
# the one case fork-sandbox-stop.sh's own publish can race this one into. The
# run's own exit code is unaffected either way: a discarded or skipped
# tidy leg is not a failed run. Every outcome (accepted/unchanged/
# discarded/skipped, with why) is
# recorded in <run-dir>/tidy.json, and mirrored into summary.json's own
# "tidy" key, on every run whose pipeline has a maintain step anywhere --
# not just when one ran last, so a reader can always tell whether the LEG
# itself ran from "skipped" alone. A pipeline with no maintain step at all
# gets no tidy.json, no "tidy" key in summary.json and no tidy: line
# anywhere in its output, leaving it exactly as it read before this
# feature existed.
#
# A run that refreshes itself. An interactive session that fills its context
# writes a hand-off and forks a fresh session rather than degrade into
# compaction. --refresh-at gives an unattended run the same move, with no
# human in the loop: when a coding leg's context crosses the threshold, a hook
# nudges it, once, through the same channel an operator addendum uses, to
# finish the step it is on, commit, write a self-contained hand-off for a
# fresh session to <run-dir>/outbox/handoff.md, and end its turn.
#
# Each leg's own threshold is not the flat --refresh-at value: it is
# eff = max(T, min(B + T, CEILING)), B being that leg's own first usage
# reading and CEILING floor(0.8 x the model's context window) -- a leg that
# starts a continuation already well into its context (a 188 KB brief was
# observed doing exactly this) still gets a real T tokens of working room
# from where IT started, capped short of the harness's own compaction, and
# an explicit --refresh-at above the ceiling is never lowered. A brief large
# enough on its own to matter here is warned about once, at launch.
#
# If the leg does write a hand-off, this script moves that file to
# <run-dir>/handoff-N.md (the record) and runs
# a fresh session on the SAME clone and branch with it as the prompt —
# continuation N, whose prompt also embeds <run-dir>/handoff-original.md, a
# verbatim snapshot of the hand-off this run itself was launched with, ahead
# of the previous leg's own hand-off. That repeats, on the same nudge-and-
# check cycle, until a leg ends with nothing waiting in the outbox (the
# ordinary ending), until --refresh-max legs have run, until a nudged leg
# ends without writing a hand-off at all, or until a leg (other than the
# first) leaves a hand-off without moving the branch or writing to its
# outbox -- a stall, ended rather than chased, since a leg that produces
# nothing is not going to start on a fresh continuation of the same
# non-progress (a review or reply seat's work is outbox files, not commits). The
# review loop above, when both flags are given, then runs once, after the
# LAST coding leg, over every commit the whole chain made.
#
# A hand-off can go stale: a session may keep working and committing long
# after writing it and never rewrite it. The inbox hook sends a Stop back
# once when the hand-off already in the outbox predates the clone's last
# commit; if the leg ends anyway (crash, timeout), this script's own check,
# after moving the hand-off to its handoff-N.md record, warns the
# continuation it forks in that leg's own prompt instead.
#
# It costs what it looks like it costs: each continuation is another whole
# session, at the same model's price. summary.json's `continuations` array
# and `refresh` field say what happened — how many legs ran, each one's exit,
# cost and usage, and how the chain ended (`none`, `empty-outbox`, `cap`,
# `no-handoff` for a nudged leg that never wrote one, or `leg-error` for a
# continuation that exited non-zero) — and `total_cost_usd` folds every
# continuation in beside the review loop's own legs. `stalled` is a leg
# (other than the first) that left a hand-off without moving the branch or
# writing to its outbox.
#
# claude only, for now. The threshold is measured in
# fork-sandbox-inbox-hook.sh, which already runs on every tool call and reads
# the transcript path off the hook payload — pi and codex have no
# hook system to measure with, so --refresh-at is refused outright on those
# harnesses.
#
# --k8s runs the same loop inside the pod, from the same shared logic
# (fork-sandbox-refresh.sh, shipped to the pod as a ConfigMap key), with the
# same default and the same --refresh-max cap. What differs: the pod never
# measures cost or tokens, so summary.json's `continuations` entries carry
# leg, exit, handoff and handoff_stale but no cost or usage; and the pod's
# records (handoff-N.md, continuation-prompt-N.md, events-continuation-N.jsonl,
# claude-stderr-continuation-N.log, refresh.json) live under /work and come
# back as run evidence rather than under a local run dir. A continuation's
# events go to events-continuation-N.jsonl, not appended to events.jsonl.
#
# Sandboxed mode trades isolation for silence: the session never asks for
# permission, because the sandbox is the boundary instead of the prompt.
#
# It does NOT run in your checkout. It runs in a throwaway `git clone
# --shared` of it, and only that clone is writable. This is the whole
# security design, not a convenience. A writable git directory is host code
# execution: a hook, or a config key such as core.fsmonitor, runs on the HOST
# the next time anyone uses git in that repo — outside the sandbox, with the
# ssh keys and the tailnet. The clone's own git directory is writable and
# therefore untrusted, so the work comes back by `git fetch`, which git
# deliberately does not let a fetched-from repository use to run commands.
# Nothing writable of yours is ever mounted, so there is no hook to plant and
# nothing to enumerate. For the same reason nothing here ever runs git inside
# the clone once the sandbox has touched it.
#
# The fetch can also rewrite what it brings back: if a returned commit's
# author AND committer both don't match your repo's own identity, this
# rewrites that commit in YOUR repo, in place, to carry your identity
# instead of leaving the mismatch for you to fix by hand. There is no flag
# to opt out. A commit your identity committed under another author (`git
# commit --author`, a teammate's patch) is deliberate and left alone. See
# `author_email_unexpected` and `authorship_normalized` in summary.json, and
# the NOTICE/WARNING summary.txt prints when either fires; deliberate
# authors are listed in `author_email_deliberate` and named in a plain
# informational line.
#
# What the session gives up:
#   - No global ~/.claude. No global CLAUDE.md, skills, scripts, settings
#     or hooks. A project .claude/ is committed, so it comes with the clone.
#   - No ssh keys, repository tokens or agent socket. Some harnesses carry only
#     the model credential described below. It commits; it cannot push.
#   - No tailnet and no VPN. The LAN stays reachable.
#   - No tmux. It cannot split panes or fork further tasks.
#   - Only committed state, with three carve-outs. Uncommitted changes,
#     .env files and anything else untracked stay behind, as does any
#     project setup a .claude/fork-worktree.sh hook would have done. The
#     carve-outs: for a node project the origin's node_modules is copied
#     into the clone and the .nvmrc node is bound read-only; a repo may
#     list untracked paths in .agents/sandbox-services/provision-ro to
#     bind read-only from the origin (a .venv, say); and a repo may stand
#     per-run services up with .agents/sandbox-services/ (see below).
# Write the handoff doc so it stands on its own, and tell the session to
# commit — uncommitted work has nothing to fetch.
#
# Per-run services. A repo opts in by committing .agents/sandbox-services/ (or
# the legacy .claude/sandbox-services/) with a compose file and a
# sandbox-services.sh. When it is present, this
# script stands the services up on the HOST as a throwaway docker compose
# project, one per run, and binds only a unix-socket directory into the
# sandbox read-write. There is no TCP path from the sandbox to the host, the
# egress pin is untouched, and the compose publishes no host ports — that
# last one is the hook's obligation, not something this script can enforce —
# so a hostile session can at worst trash its own empty per-run database. The
# services come down when the run ends, on the same trap that runs however
# the session dies. The hook is host-side code, run from a copy taken before
# the sandbox starts; for an untrusted checkout use --services-trust-ref so a
# ref that changed the hook does not run it. The full contract — the up/down
# interface, what this script guarantees, and the isolation properties a
# repo's hook must hold — is docs/sandbox-services.md.
#
# Reviewing still matters. The sandbox contains the session while it runs;
# it does not make the code it wrote safe. Read the branch before you build
# it, exactly as you would a pull request from a stranger.
#
# --harness pi runs pi (github.com/earendil-works/pi) against OpenRouter
# instead of claude,
# in the same sandbox, with the same clone and the same fetch-back. It
# needs --model, because there is no default, and it reads its key from
# ~/.config/fork-sandbox/pi.env, which claude-sandboxed requires to be
# mode 0600 and owned by you. That key is the only credential inside: no
# Claude token is copied, and the run cannot spend the subscription.
#
# It keeps the review kit. pi implements the Agent Skills standard, so the
# commit-then-review and code-review-portable skill directories and the script
# toolbox are bound in; pi is handed each skill with --skill, because its $HOME
# here is a fresh, disk-backed scratch directory with no settings file to
# discover them from. A handoff
# should ask for a skill by name rather than with a slash command.
#
# The agent kit is the same mechanism for skills of your own. Name them in
# AGENT_KIT_SKILLS in $config_dir/kit.env, or per launch with --kit-skill; each
# is bound read-only from $HOME/.claude/skills/<name> into every seat, and a pi
# leg is handed --skill for it on every leg, not only review legs.
# code-review-portable is a stand-in for the built-in /code-review, which is
# compiled into claude and so exists on no other harness.
#
# What a pi run does give up is the rendered log. It runs with --mode json,
# so events.jsonl holds one JSON AgentSessionEvent per line — agent_start,
# message_start, message_end, text, auto_compaction_start,
# auto_compaction_end, agent_end — but those are pi's own event shapes, not
# claude's stream-json, so the formatted views of fork-sandbox-status.sh —
# --result above all — still have nothing to render. Read events.jsonl
# directly, with --log and the summary alongside it.
#
# --harness pi --network sealed runs pi against a model YOU host, in a
# sandbox with no network at all. The wrapper is agent-sandboxed rather than
# claude-sandboxed: same clone, same services, same fetch-back, but egress
# is sealed and the one endpoint arrives over a unix socket. Read its
# header for how the bridge works.
#
# Three things follow. The run costs nothing, because the tokens are yours.
# Nothing secret is inside — a local endpoint needs no credential, so
# unlike a pi or a codex run there is no key in there at all. And the
# session cannot exfiltrate or reach a LAN service, because there is
# nowhere to reach.
#
# It needs an endpoint, in ~/.config/fork-sandbox/model.env, and --model
# only when the endpoint serves more than one. The review kit, the raw-text
# log caveat and the session copy are the same as --harness pi.
#
# The cost is that nothing can be fetched: no npm install, no pip install,
# no git fetch. A repo whose suite needs dependencies must provision them
# the usual way — node_modules is copied in, provision-ro binds a venv, and
# .agents/sandbox-services stands the databases up. The generated prompt
# tells the session that the network is gone, so it reports a missing
# dependency instead of trying to install one.
#
# --harness codex runs OpenAI's codex the same way. It needs no --model,
# because codex has a default of its own -- but one given is honoured, and
# passed straight to `codex exec --model`. It needs no key file either: it
# takes the ChatGPT sign-in from ~/.codex/auth.json. codex will not parse a
# credential with fields missing, so the whole file goes in — except the
# refresh token, which is replaced by a placeholder. That token is
# single-use, and a sandbox that spent it would silently log the host out
# of codex. codex refreshes only when the access token has expired, so a
# run works and cannot rotate the host's credential; when the token HAS
# expired the run refuses to start and says to log in again. The launcher
# warns when under an hour is left.
#
# codex reports tokens but no price, so a codex run has counts and a null
# cost. Its cached_input_tokens is part of input_tokens rather than a
# figure beside it, unlike claude's, which is why total_tokens is
# computed per harness and usage_source names which convention produced
# the numbers.
#
# Both report their cost where they can, which matters more here than for
# claude: an OpenRouter run spends money rather than a subscription.
# claude states the session total in its result event; pi states it
# nowhere, but records the token cost of every message in its session
# file. So the session is written inside the clone's .git, copied to
# <run-dir>/pi-session when the run ends, and totalled. Either way the
# summary carries one 'cost:' line, which is the place to look.
#
# --k8s hands the whole run to fork-sandbox-k8s.sh, which submits it as a
# Kubernetes Job, waits for it to finish, fetches the branch back and (unless
# --keep) tears the Job down. See docs/kubernetes-runs.md for the design.
# It is a thin dispatcher, not a second implementation: this script resolves
# and validates the harness and model as it does locally -- the one
# exception a model-less pi --k8s run, whose model the pod discovers and
# whose endpoint fork-sandbox-k8s.sh's install-mode-aware validation
# resolves -- then builds the
# argument list fork-sandbox-k8s.sh run already accepts, and execs it. None
# of the clone, tmux-runner or review-loop machinery below this point ever
# runs for a --k8s call.
#
# That also means most of this script's flags have nothing to attach to on a
# cluster run: they describe local-sandbox machinery -- bubblewrap, per-run
# docker-compose services, the detached tmux session, a host directory that
# persists a clone between wakes (--clone-dir) -- that a Kubernetes pod's
# filesystem, which dies with the Job, has no equivalent of, they describe
# a real capability (--prompts-dir) the cluster path has
# not been built to carry yet, or -- --claude-args alone, since --harness
# claude landed here -- the pod's own invocation of the flag's target IS
# built, but fixed: a --harness claude pod really does run the claude CLI,
# just with no flag yet to extend its rendered invocation the way a local
# claude launch can be extended. --k8s refuses each of these by name instead
# of accepting and dropping it: an operator who thinks a refused flag did
# something, when a k8s run silently ignored it, has no way to notice from
# the outside -- no error, no missing output, just a run that looks like it
# honored a flag it never saw.
#
# --review-loop is the one capability in that list that IS carried: on the
# single-leg path --k8s passes it through to fork-sandbox-k8s.sh run, which
# runs the loop POD-SIDE after the coding leg, as pi against the model
# proxy -- see fork-sandbox-k8s-review-loop.sh and docs/kubernetes-runs.md.
# --review-model is carried too, on both harnesses: models.json lists every
# distinct id among --model and --review-model, so the review leg can run a
# different pi model than the coding leg used. --review-harness stays
# refused outright for --harness pi (there is nothing to switch: that review
# loop already is pi). For --harness claude, --review-harness pi with an
# OpenRouter --review-model keeps that single-leg pi review loop; any other
# review harness (including the default, the implement harness itself), or
# a --maintainer-loop, is translated into a composed pipeline instead,
# whose shared runner seats claude review, maintain and fix legs in the
# pod on the run's own per-run claude proxy -- see "--k8s --harness
# claude" near the preset handling.
#
# --context-secret is k8s-only and rides the same dispatch: forwarded raw
# into k8s_argv below, refused on the local path (a local sandbox has no
# Secrets), and refused together with --context-ro on either path.
#
# --context-ro, --attach-dir, --thread-dir and --endpoint are the remaining
# capabilities that ARE carried: --k8s forwards --context-ro to
# fork-sandbox-k8s.sh run, which threads it to cmd_submit the same way a
# local run's own --context-ro reaches the sandbox -- see 'Getting files in'
# in docs/kubernetes-runs.md. cmd_submit applies the same
# directory-under-/var/tmp/claude-scratch/forks/, no-symlinks, 256 MiB
# constraints itself, so there is nothing left for this script's own
# local-path check, below, to duplicate for a --k8s run -- it never reaches
# that check at all. --attach-dir and --thread-dir are forwarded the same
# way, raw and unresolved, to fork-sandbox-k8s.sh's own
# fs_validate_scratch_dir-based checks, which enforce the wider
# whole-scratch-root boundary these two flags use locally (not the narrower
# forks/ prefix --context-ro enforces); the pod then presents them at the
# same /attachments and /thread paths a local run does. --endpoint names
# which
# K8S_PROXY_ENDPOINTS entry the pod talks to, and it rides the same
# dispatch: forwarded as-is, resolved against the registry on the
# fork-sandbox-k8s.sh side, where the registered names are known.
# --checkout is carried the same way: forwarded as-is, and
# fork-sandbox-k8s.sh's cmd_submit resolves it in the origin repo before
# anything is created and pushes the resolved sha as the branch's starting
# revision (and, under --review-loop, as the review base) -- so a cluster
# run can start from any ref the origin repo names, not only the repo's
# current HEAD.
#
# --pi-args is forwarded the same way: fork-sandbox-k8s.sh's submit and run
# both accept --pi-args and thread it into the pod's pi invocation -- see
# '--pi-args' under 'Model access' in docs/kubernetes-runs.md. This
# dispatcher carries the value through unvalidated; fork-sandbox-k8s.sh's
# own cross-check against --harness (a claude run never starts pi) is the
# one place that refuses it.
#
# --k8s runs also append to the durable run log described below
# (~/.claude/sandbox-runs.jsonl): --k8s forwards --task-meta to
# fork-sandbox-k8s.sh run, which threads it to cmd_submit and cmd_collect,
# the same way it threads --context-ro and --checkout. cmd_submit creates a
# run directory in exactly the shape a local run's own run directory takes
# and writes --task-meta into it; cmd_collect finalizes that directory once
# the run is known to have finished and calls sandbox-run-log.py record,
# the same tool a local run's own runner invokes. See "The durable run log"
# in docs/kubernetes-runs.md.
#
# The row is thin, though: cost and token counts live in the pod, and
# getting them out is its own piece of work, not done here -- they are
# omitted from the record entirely, never written as zero (which would
# claim the run was measured and free), rather than blocking the rest of
# the row on it.
#
# Every run's end is also appended to the durable run log,
# ~/.claude/sandbox-runs.jsonl, by sandbox-run-log.py -- whatever the
# harness and however the run ended: harness, model, exit code, commits,
# tokens, cost, the --task-meta object, and a hash plus archived copy of
# the handoff. The orchestrator judges the run later with
# `sandbox-run-log.py verdict <run-id>` (the run dir's basename is the
# id); `list` and `stats` read the log back. A machine without the tool
# skips the append rather than failing the run.

set -euo pipefail

script_dir="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
# shellcheck source-path=SCRIPTDIR
# shellcheck source=fork-sandbox-lib.sh
# shellcheck disable=SC1091  # plain shellcheck cannot follow it; use -x
source "$script_dir/fork-sandbox-lib.sh"

# The GNU flags these scripts use (realpath -m, stat -c) do not exist on the
# BSD tools of the same name, and macOS has no timeout at all. Say so here, in
# a sentence, before anything is created -- otherwise the first use fails as
# "illegal option -- m" from a tool the reader has no reason to suspect.
fs_require_gnu_tools || exit 1

formatter="$script_dir/fork-sandbox-format.sh"
status_cmd="fork-sandbox-status.sh"

# This run's private copy of $script_dir, set once the run dir exists (see
# where it is taken, below). Empty before that, and for a --k8s run, which
# stages its own, smaller set of scripts for the pod instead.
scripts_snapshot=""

# fs_snapshot_path PATH -- prints PATH, or the same helper inside the run's
# scripts snapshot when PATH is one of THIS checkout's scripts: named
# directly, or through the ~/.claude/scripts farm's symlink into it. A path
# anywhere else (another checkout linked into the farm, a stub on PATH, a
# user-supplied formatter) is not ours to pin and comes back unchanged, as
# does everything while no snapshot exists. The name used inside the
# snapshot is PATH's own, not the link target's: pi-sandboxed is a link to
# agent-sandboxed, and the pair is told apart by the name they are run as.
fs_snapshot_path() {
    local p="$1" real name
    if [[ -z "$p" || -z "$scripts_snapshot" ]]; then
        printf '%s' "$p"
        return 0
    fi
    real="$(readlink -f -- "$p" 2>/dev/null || true)"
    name="${p##*/}"
    if [[ -n "$real" && "$(dirname "$real")" == "$script_dir" ]]; then
        [[ -e "$scripts_snapshot/$name" ]] || name="${real##*/}"
        if [[ -e "$scripts_snapshot/$name" ]]; then
            printf '%s/%s' "$scripts_snapshot" "$name"
            return 0
        fi
    fi
    printf '%s' "$p"
}

# Per-machine facts a shared checkout must not carry: the model endpoint for
# a pi-local run, and the OpenRouter key for a pi run. agent-sandboxed reads
# the same directory, and honors the same override.
config_dir="${FORK_SANDBOX_CONFIG_DIR:-$HOME/.config/fork-sandbox}"

# ---------------------------------------------------------------------------
# `configure` -- discovering and installing the per-machine config above.
# See docs/configure.md for the full picture; this comment covers only the
# part that must not be casually loosened later.
#
# fork-sandbox.sh is blanket-approved in this project's own permission
# config, so once launched it runs with nobody watching. A discoverer
# (fork-sandbox-discover-<name>) is an executable found on PATH or beside
# this script -- effectively a plugin supplied by whoever set up this
# machine, not code this repo has reviewed. If a discoverer could name an
# arbitrary file to write, running `configure` would be equivalent to
# running whatever that plugin says, which defeats the point of a narrow
# blanket approval.
#
# The fix: a discoverer never supplies a path, only a `target` string of
# the form <file>:<KEY>, which is looked up in the table below -- a fixed
# set of (filename, key) pairs compiled into this script. A target that is
# not a key here is refused by name, loudly, and the candidate that named
# it is dropped without being written anywhere. Every write `configure`
# ever makes lands in $config_dir, under one of the four filenames that
# appear as a key prefix below, with no other path reachable by any flag or
# plugin. Adding a target means editing this table, in a reviewed change to
# a script the user already trusts -- not something a discoverer can do by
# itself, ever.
#
# The value half of each entry is "secret" or "plain". A "secret" target's
# file is created (or tightened) to mode 0600, and its value is never
# printed anywhere this command writes -- not in --dry-run, not in a
# confirmation, not in an error.
declare -A FS_CONFIGURE_TARGETS=(
    [pi.env:OPENROUTER_API_KEY]=secret
    [agy.env:GEMINI_API_KEY]=secret
    [agy.env:GOOGLE_GEMINI_BASE_URL]=plain
    [model.env:MODEL_ENDPOINT]=plain
    [model.env:MODEL_ID]=plain
    [model.env:MODEL_CTX]=plain
    [k8s.env:K8S_CONTEXT]=plain
    [k8s.env:K8S_NAMESPACE]=plain
    [k8s.env:K8S_IMAGE]=plain
    [k8s.env:K8S_PROXY_UPSTREAM]=plain
    [k8s.env:K8S_DENIED_PROBE]=plain
)

cmd_configure_usage() {
    cat <<'EOF'
Usage: fork-sandbox.sh configure [--remove] [--all] [--dry-run]

Discover per-machine config already on this host -- an OPENROUTER_API_KEY,
a local model endpoint, a kubectl context -- and install the pieces you
pick into ~/.config/fork-sandbox/{pi,agy,model,k8s}.env.

  --remove    show what is currently set and remove the selected keys,
              instead of adding new ones.
  --all       skip the picker and take every candidate (add) or every
              currently-set key (remove). configure refuses to run
              non-interactively without this.
  --dry-run   print what would be written or removed; write nothing.
  -h, --help  print this and exit.

See docs/configure.md, including "Adding a discoverer".
EOF
}

# Resolves the discoverer binary for one name: PATH first, then beside this
# script. Identical to fork-sandbox-k8s.sh's resolve_platform, and for the
# identical reason -- a checkout must work before install.sh has put
# anything on PATH.
fs_configure_resolve_discoverer() {
    local name="$1" bin
    bin="$(command -v "fork-sandbox-discover-$name" 2>/dev/null || true)"
    if [[ -z "$bin" && -x "$script_dir/fork-sandbox-discover-$name" ]]; then
        bin="$script_dir/fork-sandbox-discover-$name"
    fi
    printf '%s' "$bin"
}

# Prints every discoverer name found on PATH or beside this script, one per
# line, deduplicated. A name is whatever follows the fork-sandbox-discover-
# prefix in an executable file's basename.
fs_configure_discoverer_names() {
    local -A seen=()
    local -a dirs=()
    IFS=':' read -r -a dirs <<< "$PATH"
    dirs+=("$script_dir")
    local dir f name
    for dir in "${dirs[@]}"; do
        [[ -d "$dir" ]] || continue
        for f in "$dir"/fork-sandbox-discover-*; do
            [[ -f "$f" && -x "$f" ]] || continue
            name="${f##*/fork-sandbox-discover-}"
            [[ "$name" =~ ^[a-z0-9][a-z0-9_-]*$ ]] || continue
            seen["$name"]=1
        done
    done
    if (( ${#seen[@]} )); then
        printf '%s\n' "${!seen[@]}" | sort
    fi
}

# The candidate table `configure` builds by running every discoverer's
# `discover` verb. Parallel arrays rather than one structured value, because
# bash has no records: index i of each array describes one candidate.
# Filled by fs_configure_gather; read by the add path built in later
# commits.
FS_CAND_ID=()          # namespaced "<discoverer>/<id>", for display and logs
FS_CAND_RAWID=()       # the id exactly as the discoverer printed it
FS_CAND_TARGET=()      # "<file>:<KEY>", or "-" for informational
FS_CAND_LABEL=()
FS_CAND_SOURCE=()
FS_CAND_DISPLAY=()     # already-safe rendering; never a raw secret
FS_CAND_BIN=()         # the discoverer binary that produced this candidate
FS_CAND_NAME=()        # the discoverer's name, for error messages
FS_CAND_SELECTABLE=()  # 1 unless target is "-"

# Runs `discover` against every resolved discoverer and appends whatever it
# printed to the FS_CAND_* arrays above, after checking each line's target
# against FS_CONFIGURE_TARGETS. A discoverer that exits non-zero, or a line
# naming a target outside that table, is reported to stderr and skipped
# rather than aborting the whole command -- one broken, or maliciously
# steered, plugin must not take every other one down with it, and must
# never turn into a write anywhere but $config_dir.
fs_configure_gather() {
    FS_CAND_ID=(); FS_CAND_RAWID=(); FS_CAND_TARGET=(); FS_CAND_LABEL=()
    FS_CAND_SOURCE=(); FS_CAND_DISPLAY=(); FS_CAND_BIN=(); FS_CAND_NAME=()
    FS_CAND_SELECTABLE=()

    local name bin out rc id target label source display
    while IFS= read -r name; do
        [[ -n "$name" ]] || continue
        bin="$(fs_configure_resolve_discoverer "$name")"
        if [[ -z "$bin" ]]; then
            echo "Warning: configure: could not resolve fork-sandbox-discover-$name; skipping." >&2
            continue
        fi

        rc=0
        out="$("$bin" discover)" || rc=$?
        if (( rc != 0 )); then
            echo "Warning: configure: fork-sandbox-discover-$name exited $rc on 'discover'; skipping its candidates." >&2
            continue
        fi
        [[ -n "$out" ]] || continue

        while IFS=$'\t' read -r id target label source display; do
            [[ -n "$id" ]] || continue
            if [[ ! "$id" =~ ^[a-z0-9][a-z0-9_-]*$ ]]; then
                echo "Warning: configure: fork-sandbox-discover-$name printed an invalid id '$id'; dropping that candidate." >&2
                continue
            fi
            # The security boundary: a target not in the fixed table is
            # refused by name, loudly, and dropped -- never written, and
            # never silently ignored either, since a silent drop here is
            # indistinguishable from "everything is fine" to whoever is
            # reading the output of a --dry-run or a script's log.
            if [[ "$target" != "-" && -z "${FS_CONFIGURE_TARGETS[$target]+x}" ]]; then
                echo "Error: configure: fork-sandbox-discover-$name named target" >&2
                echo "'$target', which is not one of the targets this script" >&2
                echo "writes. A discoverer names a target from a fixed table," >&2
                echo "never a path -- see docs/configure.md. Dropping that candidate." >&2
                continue
            fi
            FS_CAND_ID+=("$name/$id")
            FS_CAND_RAWID+=("$id")
            FS_CAND_TARGET+=("$target")
            FS_CAND_LABEL+=("$label")
            FS_CAND_SOURCE+=("$source")
            FS_CAND_DISPLAY+=("$display")
            FS_CAND_BIN+=("$bin")
            FS_CAND_NAME+=("$name")
            if [[ "$target" == "-" ]]; then
                FS_CAND_SELECTABLE+=(0)
            else
                FS_CAND_SELECTABLE+=(1)
            fi
        done <<< "$out"
    done < <(fs_configure_discoverer_names)
}

# Calls `value <id>` on the discoverer that produced candidate $1 (an index
# into the FS_CAND_* arrays) and prints the raw value on stdout. This is the
# second half of the two-phase protocol: a secret's real value is read only
# for a candidate the user actually selected, never while the picker is
# still deciding.
fs_configure_fetch_value() {
    local idx="$1" bin rawid rc out
    bin="${FS_CAND_BIN[$idx]}"
    rawid="${FS_CAND_RAWID[$idx]}"
    rc=0
    out="$("$bin" value "$rawid")" || rc=$?
    if (( rc != 0 )); then
        echo "Warning: configure: fork-sandbox-discover-${FS_CAND_NAME[$idx]} could not produce a value for '$rawid'; skipping." >&2
        return 1
    fi
    printf '%s' "$out"
}

# The result of the most recent fs_configure_select call: indices into
# whatever display array was passed to it. A global rather than a return
# value, because bash has no way to return an array from a function.
FS_CONFIGURE_SELECTED=()

# The picker. $1 and $2 name (by nameref) two same-length arrays: display
# lines and a 1/0 selectable flag per line. $3 is a header string, $4
# whether --all was given.
#
# fzf when it is on PATH and stdout is a tty; a numbered plain-text list
# otherwise. Not a tty and no --all is refused outright -- configure is
# meant to be looked at, and silently selecting everything when nobody
# could see what "everything" was would be a surprise, not a convenience.
# --all skips both UIs and takes every selectable line.
#
# An unselectable line (target "-", an informational candidate) is shown in
# both UIs so the user knows it exists, but is filtered back out of
# whatever they picked -- fzf has no per-line disable, so this is done
# after the fact rather than by refusing the keystroke.
fs_configure_select() {
    local -n _fcs_lines="$1"
    local -n _fcs_selectable="$2"
    local header="$3" all="$4"
    FS_CONFIGURE_SELECTED=()

    local n="${#_fcs_lines[@]}"
    (( n > 0 )) || return 0

    if [[ "$all" == true ]]; then
        local i
        for i in "${!_fcs_lines[@]}"; do
            [[ "${_fcs_selectable[$i]}" == 1 ]] && FS_CONFIGURE_SELECTED+=("$i")
        done
        return 0
    fi

    if [[ ! -t 0 || ! -t 1 ]]; then
        echo "Error: configure is interactive and needs a terminal to pick" >&2
        echo "candidates. Pass --all to take every candidate non-interactively" >&2
        echo "-- the mode a script driving this should use." >&2
        return 1
    fi

    if command -v fzf >/dev/null 2>&1; then
        local i input out sel_idx rest
        input=""
        for i in "${!_fcs_lines[@]}"; do
            if [[ "${_fcs_selectable[$i]}" == 1 ]]; then
                input+="$i"$'\t'"${_fcs_lines[$i]}"$'\n'
            else
                input+="$i"$'\t'"(info, not selectable) ${_fcs_lines[$i]}"$'\n'
            fi
        done
        out="$(printf '%s' "$input" | fzf --multi --delimiter=$'\t' --with-nth=2.. \
            --header="$header (TAB to select, ENTER to confirm)")" || true
        while IFS=$'\t' read -r sel_idx rest; do
            [[ -n "$sel_idx" ]] || continue
            [[ "${_fcs_selectable[$sel_idx]}" == 1 ]] || continue
            FS_CONFIGURE_SELECTED+=("$sel_idx")
        done <<< "$out"
    else
        local i reply tok idx
        echo "$header" >&2
        for i in "${!_fcs_lines[@]}"; do
            if [[ "${_fcs_selectable[$i]}" == 1 ]]; then
                printf '  %d) %s\n' "$((i + 1))" "${_fcs_lines[$i]}" >&2
            else
                printf '  -) %s (informational, not selectable)\n' "${_fcs_lines[$i]}" >&2
            fi
        done
        printf 'Pick numbers separated by spaces, "all", or empty to cancel: ' >&2
        read -r reply
        if [[ -z "$reply" ]]; then
            return 0
        fi
        if [[ "$reply" == all ]]; then
            for i in "${!_fcs_lines[@]}"; do
                [[ "${_fcs_selectable[$i]}" == 1 ]] && FS_CONFIGURE_SELECTED+=("$i")
            done
        else
            for tok in $reply; do
                [[ "$tok" =~ ^[0-9]+$ ]] || continue
                idx=$((tok - 1))
                (( idx >= 0 && idx < n )) || continue
                [[ "${_fcs_selectable[$idx]}" == 1 ]] && FS_CONFIGURE_SELECTED+=("$idx")
            done
        fi
    fi
    return 0
}

# Checked before a value is ever written. $1 is the target ("<file>:<KEY>"),
# $2 the raw value a discoverer's `value` verb printed.
fs_configure_validate_value() {
    local target="$1" value="$2" key
    if [[ "$value" =~ ^[[:space:]]*$ ]]; then
        echo "Error: configure: empty value for $target; refusing to write it." >&2
        return 1
    fi
    # A newline here would inject a second NAME=VALUE line into the env
    # file this is merged into -- a real escalation when the file is
    # k8s.env, where K8S_CONTEXT picks the cluster a run talks to. Checked
    # before fs_reject_unsafe_chars below too, so the reason is specific
    # rather than folded into that helper's generic message.
    if [[ "$value" == *$'\n'* || "$value" == *$'\r'* ]]; then
        echo "Error: configure: value for $target contains a newline or" >&2
        echo "carriage return. Writing it verbatim would inject a second" >&2
        echo "NAME=VALUE line into the env file. Refusing." >&2
        return 1
    fi
    fs_reject_unsafe_chars "$value" || return 1
    key="${target#*:}"
    case "$key" in
        MODEL_ENDPOINT|K8S_PROXY_UPSTREAM)
            if [[ ! "$value" =~ ^https?:// ]]; then
                echo "Error: configure: '$key' must look like a URL (http://" >&2
                echo "or https://); refusing to write it." >&2
                return 1
            fi
            ;;
    esac
    return 0
}

# Writes one target's value into its file under $config_dir, merging rather
# than clobbering: an existing NAME=VALUE line for this key is replaced in
# place (first match, the same semantics fs_read_env_value reads back), and
# every other line -- other keys, comments, blank lines -- survives
# untouched. Builds a temp file beside the target and mv's it into place,
# the atomic-write discipline used throughout this repo.
#
# A file receiving a "secret" target is created, or tightened, to mode
# 0600; tightening an existing looser file is reported on stderr rather
# than done silently, since a silent permission change is as confusing as
# silently leaving one too loose.
fs_configure_write_target() {
    local target="$1" value="$2" secret="$3"
    local file key tmp replaced=false line existing_mode=""
    file="$config_dir/${target%%:*}"
    key="${target#*:}"
    tmp="$file.part"

    if [[ -f "$file" ]]; then
        existing_mode="$("$FS_STAT" -c '%a' -- "$file")"
    fi

    : > "$tmp"
    # Tighten BEFORE the value goes in, not after. The temp file is created
    # with the ambient umask -- commonly 0644 -- and $config_dir itself is
    # world-executable, so chmodding only once the merge loop below had
    # already written the secret would leave it readable by any other local
    # user for the length of that loop. A test can only observe the final
    # mode, so this window would pass every assertion while still being a
    # real exposure.
    [[ "$secret" == secret ]] && chmod 0600 -- "$tmp"
    if [[ -f "$file" ]]; then
        while IFS= read -r line || [[ -n "$line" ]]; do
            if [[ "$replaced" == false && "$line" == "$key="* ]]; then
                printf '%s=%s\n' "$key" "$value" >> "$tmp"
                replaced=true
            else
                printf '%s\n' "$line" >> "$tmp"
            fi
        done < "$file"
    fi
    if [[ "$replaced" == false ]]; then
        printf '%s=%s\n' "$key" "$value" >> "$tmp"
    fi

    if [[ "$secret" == secret ]]; then
        chmod 0600 -- "$tmp"
        if [[ -n "$existing_mode" && "$existing_mode" != "600" ]]; then
            echo "fork-sandbox: configure: tightening $file to mode 0600 (was $existing_mode) because it now holds a secret." >&2
        fi
    elif [[ -n "$existing_mode" ]]; then
        chmod "$existing_mode" -- "$tmp"
    fi

    mv -- "$tmp" "$file"
}

fs_configure_do_add() {
    local all="$1" dry_run="$2"
    fs_configure_gather

    local n="${#FS_CAND_ID[@]}"
    if (( n == 0 )); then
        echo "fork-sandbox: configure: no discoverers found any candidates." >&2
        return 0
    fi

    local -a fs_configure_display=()
    local i target key file existing marker
    for i in "${!FS_CAND_ID[@]}"; do
        target="${FS_CAND_TARGET[$i]}"
        marker=""
        if [[ "$target" != "-" ]]; then
            file="$config_dir/${target%%:*}"
            key="${target#*:}"
            existing="$(fs_read_env_value "$file" "$key" || true)"
            [[ -n "$existing" ]] && marker=" (replaces existing)"
        fi
        fs_configure_display+=("${FS_CAND_LABEL[$i]} [$target] -- ${FS_CAND_SOURCE[$i]}: ${FS_CAND_DISPLAY[$i]}${marker}")
    done

    fs_configure_select fs_configure_display FS_CAND_SELECTABLE \
        "configure: pick what to install" "$all" || exit 1

    if (( ${#FS_CONFIGURE_SELECTED[@]} == 0 )); then
        echo "fork-sandbox: configure: nothing selected." >&2
        return 0
    fi

    local idx value secret
    for idx in "${FS_CONFIGURE_SELECTED[@]}"; do
        target="${FS_CAND_TARGET[$idx]}"
        secret="${FS_CONFIGURE_TARGETS[$target]}"
        value="$(fs_configure_fetch_value "$idx")" || continue
        if ! fs_configure_validate_value "$target" "$value"; then
            echo "Warning: configure: dropping ${FS_CAND_ID[$idx]} (see error above)." >&2
            continue
        fi
        if [[ "$dry_run" == true ]]; then
            echo "[dry-run] would write $target from ${FS_CAND_ID[$idx]} (${FS_CAND_DISPLAY[$idx]})" >&2
            continue
        fi
        fs_configure_write_target "$target" "$value" "$secret"
        echo "fork-sandbox: configure: wrote $target from ${FS_CAND_ID[$idx]}." >&2
    done
}

# Deletes every line matching "<KEY>=" from $target's file, leaving every
# other line -- other keys, comments, blank lines -- intact. The same
# temp-file-then-mv discipline as the writer. If the file ends up empty,
# it is left in place rather than removed: deleting a file the user may
# have hand-commented would be a surprise nobody asked for.
fs_configure_remove_target() {
    local target="$1" file key tmp line existing_mode
    file="$config_dir/${target%%:*}"
    key="${target#*:}"
    [[ -f "$file" ]] || return 0
    existing_mode="$("$FS_STAT" -c '%a' -- "$file")"
    tmp="$file.part"
    : > "$tmp"
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" == "$key="* ]] && continue
        printf '%s\n' "$line" >> "$tmp"
    done < "$file"
    chmod "$existing_mode" -- "$tmp"
    mv -- "$tmp" "$file"
}

fs_configure_do_remove() {
    local all="$1" dry_run="$2"
    local -a rm_target=() rm_display=() rm_selectable=()
    local target secret file key value

    for target in "${!FS_CONFIGURE_TARGETS[@]}"; do
        secret="${FS_CONFIGURE_TARGETS[$target]}"
        file="$config_dir/${target%%:*}"
        key="${target#*:}"
        value="$(fs_read_env_value "$file" "$key" || true)"
        [[ -n "$value" ]] || continue
        rm_target+=("$target")
        if [[ "$secret" == secret ]]; then
            rm_display+=("$target = $(fs_mask_secret "$value")")
        else
            rm_display+=("$target = $value")
        fi
        rm_selectable+=(1)
    done

    if (( ${#rm_target[@]} == 0 )); then
        echo "fork-sandbox: configure --remove: nothing currently set in $config_dir." >&2
        return 0
    fi

    fs_configure_select rm_display rm_selectable \
        "configure --remove: pick what to remove" "$all" || exit 1

    if (( ${#FS_CONFIGURE_SELECTED[@]} == 0 )); then
        echo "fork-sandbox: configure --remove: nothing selected." >&2
        return 0
    fi

    # A second confirmation on top of the picker's own ENTER-to-confirm
    # gesture, because removal is destructive and --all bypasses the picker
    # entirely -- there is otherwise no point at which a non-interactive
    # removal of everything currently configured gets a chance to be
    # stopped.
    if [[ "$all" != true && "$dry_run" != true ]]; then
        local reply
        printf 'Remove %d key(s) from %s? [y/N] ' "${#FS_CONFIGURE_SELECTED[@]}" "$config_dir" >&2
        read -r reply
        if [[ ! "$reply" =~ ^[Yy]$ ]]; then
            echo "fork-sandbox: configure --remove: cancelled." >&2
            return 0
        fi
    fi

    local idx
    for idx in "${FS_CONFIGURE_SELECTED[@]}"; do
        target="${rm_target[$idx]}"
        if [[ "$dry_run" == true ]]; then
            echo "[dry-run] would remove $target" >&2
            continue
        fi
        fs_configure_remove_target "$target"
        echo "fork-sandbox: configure --remove: removed $target." >&2
    done
}

cmd_configure() {
    local remove=false all=false dry_run=false
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --remove) remove=true; shift ;;
            --all) all=true; shift ;;
            --dry-run) dry_run=true; shift ;;
            -h|--help) cmd_configure_usage; exit 0 ;;
            *)
                echo "Error: configure: unknown option '$1'." >&2
                echo "Run 'fork-sandbox.sh configure --help' for the options." >&2
                exit 1
                ;;
        esac
    done

    mkdir -p -- "$config_dir"

    if [[ "$remove" == true ]]; then
        fs_configure_do_remove "$all" "$dry_run"
    else
        fs_configure_do_add "$all" "$dry_run"
    fi
}

# Intercepted before the flag-parsing loop below, and before config_dir's
# usual readers care what $1 is: the loop that follows treats $1 as either
# an option or the leading `<project-path>` positional, and `configure`
# would otherwise be mistaken for one or the other. This is the same place
# fork-sandbox-k8s.sh intercepts -h/--help, for the same reason.
if [[ "${1-}" == configure ]]; then
    shift
    cmd_configure "$@"
    exit 0
fi

# --resume is intercepted here too, for the same reason `configure` is: the
# flag-parsing loop below has no notion of it, and giving it one would mean
# threading a whole second CLI's worth of validation, locking and
# detachment through 9000 lines this orchestration does not need to touch.
# Scanned by hand rather than folded into the real loop because it must run
# before ANY of that loop's own flags are consumed -- --resume computes
# several of them (--session-state, --resume-session, --branch) itself and
# refuses them if the caller also gave them directly (see
# fork-sandbox-resume-lib.sh). self is this same script, resolved once, so
# the resume orchestrator's detached worker can re-invoke it as a plain
# (non---resume) run without guessing its own path.
# shellcheck disable=SC2034  # read by fork-sandbox-resume-lib.sh
self="$(readlink -f "${BASH_SOURCE[0]}")"
fs_resume_state_dir="" fs_resume_base=""
fs_resume_fwd=()
fs_resume_i=0
fs_resume_argv=("$@")
while (( fs_resume_i < ${#fs_resume_argv[@]} )); do
    case "${fs_resume_argv[$fs_resume_i]}" in
        --resume)
            fs_resume_state_dir="${fs_resume_argv[$((fs_resume_i+1))]:?--resume requires a directory}"
            fs_resume_i=$(( fs_resume_i + 2 ))
            ;;
        --base)
            fs_resume_base="${fs_resume_argv[$((fs_resume_i+1))]:?--base requires a branch name}"
            fs_resume_i=$(( fs_resume_i + 2 ))
            ;;
        *)
            fs_resume_fwd+=("${fs_resume_argv[$fs_resume_i]}")
            fs_resume_i=$(( fs_resume_i + 1 ))
            ;;
    esac
done
if [[ -n "$fs_resume_base" && -z "$fs_resume_state_dir" ]]; then
    echo "Error: --base requires --resume." >&2
    exit 1
fi
if [[ -n "$fs_resume_state_dir" ]]; then
    for fs_resume_arg in "${fs_resume_fwd[@]}"; do
        if [[ "$fs_resume_arg" == --no-repo ]]; then
            echo "Error: --no-repo cannot be combined with --resume: a --no-repo" >&2
            echo "run has no branch to resume." >&2
            exit 1
        fi
    done
    # shellcheck source-path=SCRIPTDIR
    # shellcheck source=fork-sandbox-resume-lib.sh
    # shellcheck disable=SC1091
    source "$script_dir/fork-sandbox-resume-lib.sh"
    fs_resume_main "$fs_resume_state_dir" "$fs_resume_base" "${fs_resume_fwd[@]}"
    exit $?
fi

usage() {
    # The header block is the documentation: print it from line 2 down to the
    # first non-comment line, minus shellcheck directives.
    sed -n '2,/^[^#]/{ /^# shellcheck /d; /^#/s/^# \?//p }' "$0"
}

display_config_path() {
    local path="$1"
    if [[ "$path" == "$HOME"/* ]]; then
        # Literal display text, not a path for the shell to expand.
        # shellcheck disable=SC2088
        printf '~/%s' "${path#"$HOME"/}"
    else
        printf '%s' "$path"
    fi
}

branch=""
checkout_ref=""
allow_existing_branch=false
model=""
model_option=""
model_given=false
model_unchecked=false
review_model=""
harness_spec="claude"
harness_given=false
harness=""
combined_model=""
review_harness_spec=""
review_harness_given=false
review_harness=""
review_combined_model=""
# The per-leg network value ("pinned" or "sealed"). Empty/unset means
# "not sealed" everywhere it is compared -- there is no --review-network
# or --maintainer-network flag, so review/maintainer/fix legs only become
# sealed via the pi-local alias or a preset's per-seat network: key.
network=""
review_network=""
dry_run=false
claude_extra_args=""
effort_arg=""
pi_extra_args=""
codex_extra_args=""
# agy's per-seat arguments for the code seat. No flag sets it directly: it
# comes from a preset agent's agy-args key or from --effort on an agy run,
# and it only ever holds `--effort <level>` (fork-sandbox-preset-parse.py's
# allowlist, rechecked in fs_resolve_harness's agy arm).
agy_extra_args=""
sandbox_args=""
task_meta=""
context_ro=""
context_secret=""
fixtures_dir=""
attach_dir=""
thread_dir=""
session_state=""
resume_session=""
session_id_arg=""
claude_credentials=""
clone_dir_flag=""
review_loop_arg=""
review_loop_cap=0
maintainer_loop_arg=""
maintainer_loop_cap=0
maintainer_harness_spec=""
maintainer_harness_given=false
maintainer_harness=""
maintainer_combined_model=""
maintainer_model=""
maintainer_network=""
preset_name=""
preset_file=""
# What messages call the preset: its file, or the --pipeline spec.
preset_label=""
pipeline_spec=""
preset_sha256=""
preset_staged_bytes=""
# Preset-only pipeline knobs -- no flag sets these, the preset compiler
# below does (docs/presets.md): a fix seat of its own per loop, and repeat
# counts for coding legs. Empty harness / repeat 1 is the engine's old
# behavior exactly.
fix_harness=""
fix_model=""
fix_repeat=1
fix_network=""
fix_extra_args=""
mntfix_harness=""
mntfix_model=""
mntfix_repeat=1
mntfix_network=""
mntfix_extra_args=""
# The review / maintain seats' own agent's extra arguments (a preset's
# claude-args/pi-args/codex-args on that agent), empty on a flag-only run.
review_extra_args=""
mnt_extra_args=""
code_repeat=1
review_only=false
mode=run
review_base_ref=""
foreground=false
keep_session=false
no_services=false
require_services=false
services_trust_ref=""
services_env=()
prompts_dir_arg=""
refresh_at_arg=""
refresh_at_given=false
refresh_max_arg=""
tidy_timeout_secs="$FS_TIDY_TIMEOUT_SECS"
# --review-brief's source file, and its staged copy in the run dir (set once
# the run dir exists; the prompt renderer appends the copy).
review_brief_file=""
review_brief_copy=""
# --wake-reply: this run is a postmaster mail wake; its commit-capable legs
# are told the reply file's place (wake_reply_outbox, set once the outbox
# path is known).
wake_reply=false
wake_reply_outbox=""
# --finalize-script / --finalize-floor: the history step the runner runs
# after the last leg (see the runner's finalize block).
finalize_script_file=""
finalize_floor=""
# --cover-only: the base a cover-only retry measures against (see the flag's
# header entry and the runner's cover-only guard).
cover_only_base=""
kit_skill_flags=()
k8s_mode=false
# --no-repo: the run has no project. See the header.
no_repo=false
# Set true only inside the --k8s dispatch block, for a composed (non-
# legacy-shaped) preset -- declared here, unconditionally, so every
# later read of it (under this script's own set -u) is defined on a
# plain local run too, which never enters that block at all.
k8s_runner_mode=false
k8s_timeout=""
k8s_keep=false
k8s_outbox_dir=""
k8s_endpoint=""
# --model-endpoint: a sealed pi run's endpoint URL, in place of model.env's
# MODEL_ENDPOINT. Empty when not given.
model_endpoint_arg=""
k8s_endpoint_given=false
k8s_image=""
k8s_allow_ns_raw=()
k8s_reach_probe_raw=()
k8s_host_alias_raw=()
k8s_agent_resources_raw=()
k8s_extra_refs_raw=()
k8s_cluster_arg=""
k8s_cluster_given=false
outbox_max_arg=""
network_arg="pinned"
network_given=false
harness_alias_pi_local=false
wait_requested=false
wait_timeout_arg=""

while [[ "${1:-}" == -* ]]; do
    case "$1" in
        --branch)
            branch="${2:?--branch requires a name}"
            shift 2
            ;;
        --allow-existing-branch)
            # Internal: skips fs_check_branch_free below. The ONLY caller
            # that deliberately targets a branch expected to already exist
            # is fork-sandbox-resume-lib.sh's own inner invocation (a
            # --resume --base continuation, fast-forwarding a moving
            # branch) -- not a documented end-user flag.
            allow_existing_branch=true
            shift
            ;;
        --harness)
            harness_spec="${2:?--harness requires claude, pi, codex or agy}"
            harness_given=true
            shift 2
            ;;
        --checkout)
            checkout_ref="${2:?--checkout requires a ref}"
            shift 2
            ;;
        --review-only)
            review_only=true
            echo "fork-sandbox: --review-only is deprecated; use a read-only" >&2
            echo "--pipeline instead, e.g. --pipeline rsonnet (docs/presets.md)." >&2
            shift
            ;;
        --review-base)
            review_base_ref="${2:?--review-base requires a ref}"
            shift 2
            ;;
        --model)
            model_option="${2:?--model requires a value}"
            model_given=true
            shift 2
            ;;
        --model-unchecked)
            model_unchecked=true
            shift
            ;;
        --dry-run)
            dry_run=true
            shift
            ;;
        --review-model)
            review_model="${2:?--review-model requires a value}"
            shift 2
            ;;
        --review-harness)
            review_harness_spec="${2:?--review-harness requires claude, pi, codex or agy}"
            review_harness_given=true
            shift 2
            ;;
        --claude-args)
            claude_extra_args="${2:?--claude-args requires a value}"
            shift 2
            ;;
        --effort)
            effort_arg="${2:?--effort requires a level}"
            fs_effort_ok "$effort_arg" || {
                echo "Error: --effort must be one of: $FS_EFFORT_LEVELS (got '$effort_arg')." >&2
                exit 1
            }
            shift 2
            ;;
        --pi-args)
            pi_extra_args="${2:?--pi-args requires a value}"
            shift 2
            ;;
        --codex-args)
            codex_extra_args="${2:?--codex-args requires a value}"
            shift 2
            ;;
        --sandbox-args)
            sandbox_args="${2:?--sandbox-args requires a value}"
            shift 2
            ;;
        --task-meta)
            task_meta="${2:?--task-meta requires a JSON object}"
            shift 2
            ;;
        --context-ro)
            context_ro="${2:?--context-ro requires a directory}"
            shift 2
            ;;
        --context-secret)
            context_secret="${2:?--context-secret requires a Secret name}"
            shift 2
            ;;
        --fixtures)
            fixtures_dir="${2:?--fixtures requires a directory}"
            shift 2
            ;;
        --attach-dir)
            attach_dir="${2:?--attach-dir requires a directory}"
            shift 2
            ;;
        --thread-dir)
            thread_dir="${2:?--thread-dir requires a directory}"
            shift 2
            ;;
        --session-state)
            session_state="${2:?--session-state requires a directory}"
            shift 2
            ;;
        --resume-session)
            resume_session="${2:?--resume-session requires a session id}"
            shift 2
            ;;
        --session-id)
            session_id_arg="${2:?--session-id requires a session id}"
            shift 2
            ;;
        --clone-dir)
            clone_dir_flag="${2:?--clone-dir requires a directory}"
            shift 2
            ;;
        --claude-credentials)
            claude_credentials="${2:?--claude-credentials requires a path}"
            shift 2
            ;;
        --review-loop)
            review_loop_arg="${2:?--review-loop requires a positive integer}"
            shift 2
            ;;
        --maintainer-loop)
            maintainer_loop_arg="${2:?--maintainer-loop requires a positive integer}"
            shift 2
            ;;
        --maintainer-model)
            maintainer_model="${2:?--maintainer-model requires a value}"
            shift 2
            ;;
        --maintainer-harness)
            maintainer_harness_spec="${2:?--maintainer-harness requires claude, pi, codex or agy}"
            maintainer_harness_given=true
            shift 2
            ;;
        --preset)
            preset_name="${2:?--preset requires a preset name}"
            shift 2
            ;;
        --pipeline)
            pipeline_spec="${2:?--pipeline requires a spec, e.g. csonnet2-rsol2-mopus2}"
            shift 2
            ;;
        --foreground|--no-window)
            # --no-window is the old name, kept so existing callers work.
            foreground=true
            shift
            ;;
        --keep-session)
            keep_session=true
            shift
            ;;
        --no-services)
            no_services=true
            shift
            ;;
        --require-services)
            require_services=true
            shift
            ;;
        --services-trust-ref)
            services_trust_ref="${2:?--services-trust-ref requires a ref}"
            shift 2
            ;;
        --services-env)
            services_env+=("${2:?--services-env requires KEY=VALUE}")
            shift 2
            ;;
        --prompts-dir)
            prompts_dir_arg="${2:?--prompts-dir requires a directory}"
            shift 2
            ;;
        --refresh-at)
            refresh_at_arg="${2:?--refresh-at requires a fraction or a token count}"
            refresh_at_given=true
            shift 2
            ;;
        --refresh-max)
            refresh_max_arg="${2:?--refresh-max requires a non-negative integer}"
            shift 2
            ;;
        --tidy-timeout)
            tidy_timeout_secs="${2:?--tidy-timeout requires a number of seconds}"
            shift 2
            if [[ ! "$tidy_timeout_secs" =~ ^[0-9]+$ ]] || (( 10#$tidy_timeout_secs == 0 )); then
                echo "Error: --tidy-timeout takes a positive integer number of" >&2
                echo "seconds, not '$tidy_timeout_secs'." >&2
                exit 1
            fi
            ;;
        --review-brief)
            review_brief_file="${2:?--review-brief requires a file}"
            shift 2
            ;;
        --wake-reply)
            wake_reply=true
            shift
            ;;
        --finalize-script)
            finalize_script_file="${2:?--finalize-script requires a file}"
            shift 2
            ;;
        --finalize-floor)
            finalize_floor="${2:?--finalize-floor requires a commit sha}"
            shift 2
            ;;
        --cover-only)
            cover_only_base="${2:?--cover-only requires a commit sha}"
            shift 2
            ;;
        --kit-skill)
            kit_skill_flags+=("${2:?--kit-skill requires a skill name}")
            shift 2
            ;;
        --k8s)
            k8s_mode=true
            shift
            ;;
        --no-repo)
            no_repo=true
            shift
            ;;
        --timeout)
            k8s_timeout="${2:?--timeout requires a number of seconds}"
            shift 2
            ;;
        --keep)
            k8s_keep=true
            shift
            ;;
        --outbox-dir)
            k8s_outbox_dir="${2:?--outbox-dir requires a path}"
            shift 2
            ;;
        --endpoint)
            k8s_endpoint="${2:?--endpoint requires a name}"
            k8s_endpoint_given=true
            # The RFC 1123 label shape fork-sandbox-k8s.sh's
            # parse_proxy_endpoints registers names under: no underscore,
            # no trailing hyphen. Validate the same shape here, so a name
            # the registry can never hold fails at parse with the right
            # reason instead of at submit with 'not registered'.
            if [[ ! "$k8s_endpoint" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]]; then
                echo "Error: --endpoint takes a name matching ^[a-z0-9]([a-z0-9-]*[a-z0-9])?\$," >&2
                echo "not '$k8s_endpoint'. It names a K8S_PROXY_ENDPOINTS entry, and" >&2
                echo "fork-sandbox-k8s.sh refuses to register a name that does not" >&2
                echo "match that shape (it becomes a /e/<name>/v1 path segment)." >&2
                exit 1
            fi
            shift 2
            ;;
        --image)
            k8s_image="${2:?--image requires an image reference}"
            shift 2
            ;;
        --allow-namespace)
            k8s_allow_ns_raw+=("${2:?--allow-namespace requires NS[:PORT]}")
            shift 2
            ;;
        --reach-probe)
            k8s_reach_probe_raw+=("${2:?--reach-probe requires HOST:PORT}")
            shift 2
            ;;
        --host-alias)
            k8s_host_alias_raw+=("${2:?--host-alias requires IP=HOST[,HOST...]}")
            shift 2
            ;;
        --agent-resources)
            # Kept as a list so a second flag reaches fork-sandbox-k8s.sh,
            # which refuses it, instead of silently replacing the first.
            k8s_agent_resources_raw+=("${2:?--agent-resources requires cpu=QTY[,memory=QTY]}")
            shift 2
            ;;
        --extra-ref)
            k8s_extra_refs_raw+=("${2:?--extra-ref requires <name>=<sha>}")
            shift 2
            ;;
        --k8s-cluster)
            k8s_cluster_arg="${2:?--k8s-cluster requires a cluster name}"
            k8s_cluster_given=true
            shift 2
            ;;
        --outbox-max)
            outbox_max_arg="${2:?--outbox-max requires a size}"
            shift 2
            ;;
        --network)
            network_arg="${2:?--network requires 'pinned' or 'sealed'}"
            network_given=true
            case "$network_arg" in
                pinned|sealed) ;;
                *)
                    echo "Error: --network takes 'pinned' or 'sealed', not" >&2
                    echo "'$network_arg'." >&2
                    exit 1
                    ;;
            esac
            shift 2
            ;;
        --model-endpoint)
            model_endpoint_arg="${2:?--model-endpoint requires a URL}"
            shift 2
            ;;
        --wait)
            wait_requested=true
            shift
            ;;
        --wait-timeout)
            wait_timeout_arg="${2:?--wait-timeout requires a number of seconds}"
            # Numeric zero-check, not string ("00" is a digit string but a
            # string != "0" comparison lets it through, and `timeout
            # --foreground 00 ...` expires immediately -- 10#$x forces
            # base-10 so a leading-zero numeral like "008" isn't misread
            # as octal here either.
            if [[ ! "$wait_timeout_arg" =~ ^[0-9]+$ ]] || (( 10#$wait_timeout_arg == 0 )); then
                echo "Error: --wait-timeout takes a positive integer number of" >&2
                echo "seconds, not '$wait_timeout_arg'." >&2
                exit 1
            fi
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            echo "Run 'fork-sandbox.sh --help' for the options." >&2
            exit 1
            ;;
    esac
done

if $require_services; then
    if $no_services; then
        echo "Error: --require-services conflicts with --no-services." >&2
        exit 1
    fi
    if $k8s_mode; then
        echo "Error: --require-services is local only and cannot be used with --k8s." >&2
        exit 1
    fi
fi

if (( ${#services_env[@]} )); then
    fs_services_env_check "$config_dir" "${services_env[@]}" || exit 1
fi

# --wait's refusals are checked here, right after parsing and before the
# positional args are required, because everything they depend on
# (k8s_mode, foreground, wait_requested, wait_timeout_arg) is already known
# and none of them need a real project path or handoff file to be wrong.
#
# Only two refusals live below, not the three the wait round's handoff
# asked for. It also named "--wait with --exec: exec replaces the
# process; there is nothing to wait for" -- but `run` has no --exec flag
# in this codebase (--exec exists only as claude-sandboxed's own internal
# wrapper flag; grep the case statement above, from --branch through
# --wait-timeout: no --exec case). There is nothing here for that
# refusal to guard, so it is left out rather than added against a flag
# that does not exist.
if $wait_requested; then
    if [[ "$k8s_mode" == true ]]; then
        echo "Error: --wait is not supported with --k8s. v1 only waits on a" >&2
        echo "local run; watch a cluster run with" >&2
        echo "fork-sandbox-status.sh --monitor-terminal against its run dir" >&2
        echo "instead." >&2
        exit 1
    fi
    if $foreground; then
        echo "Error: --wait is redundant with --foreground -- a foreground" >&2
        echo "run already blocks until it ends." >&2
        exit 1
    fi
fi
if [[ -n "$wait_timeout_arg" ]] && ! $wait_requested; then
    echo "Error: --wait-timeout requires --wait." >&2
    exit 1
fi

# --k8s-cluster picks which k8s-<name>.env every fork-sandbox-k8s.sh this
# run starts reads. Checked here, ahead of everything that creates anything,
# and exported rather than threaded through each argv: the single-leg exec,
# the composed run's own exec and anything either spawns all inherit it.
# fork-sandbox-k8s.sh checks the name too; this copy only refuses earlier.
if [[ "$k8s_cluster_given" == true ]]; then
    if [[ "$k8s_mode" != true ]]; then
        echo "Error: --k8s-cluster only applies with --k8s, which passes it on" >&2
        echo "to fork-sandbox-k8s.sh. Add --k8s, or drop the flag." >&2
        exit 1
    fi
    if (( ${#k8s_cluster_arg} > 63 )) \
        || [[ ! "$k8s_cluster_arg" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]]; then
        echo "Error: --k8s-cluster '$k8s_cluster_arg' is not a valid cluster name:" >&2
        echo "at most 63 lowercase letters, digits and '-', starting and ending" >&2
        echo "with a letter or digit." >&2
        exit 1
    fi
    export FORK_SANDBOX_K8S_CLUSTER="$k8s_cluster_arg"
fi

# Both populate /work/context in a pod, so they cannot be combined. Checked
# here, ahead of everything that creates anything, on either path.
if [[ -n "$context_secret" && -n "$context_ro" ]]; then
    echo "Error: --context-secret and --context-ro cannot be combined: both" >&2
    echo "populate /work/context." >&2
    exit 1
fi

if $no_repo; then
    # --no-repo hands over no project, so the one positional is the handoff.
    # Everything that presupposes a repo or commits is refused here, by name,
    # before anything is created. The handoff, --attach-dir and --thread-dir
    # checks further down are untouched: only the project-root check is
    # skipped, because nothing is handed over.
    no_repo_conflict=""
    if [[ "$k8s_mode" == true ]]; then no_repo_conflict="--k8s"
    elif [[ -n "$branch" ]]; then no_repo_conflict="--branch"
    elif [[ -n "$checkout_ref" ]]; then no_repo_conflict="--checkout"
    elif [[ "$review_only" == true ]]; then no_repo_conflict="--review-only"
    elif [[ -n "$review_loop_arg" ]]; then no_repo_conflict="--review-loop"
    elif [[ -n "$maintainer_loop_arg" ]]; then no_repo_conflict="--maintainer-loop"
    elif [[ -n "$preset_name" ]]; then no_repo_conflict="--preset"
    elif [[ -n "$pipeline_spec" ]]; then no_repo_conflict="--pipeline"
    elif [[ -n "$review_base_ref" ]]; then no_repo_conflict="--review-base"
    elif [[ -n "$clone_dir_flag" ]]; then no_repo_conflict="--clone-dir"
    elif [[ -n "$cover_only_base" ]]; then no_repo_conflict="--cover-only"
    elif [[ -n "$finalize_script_file" ]]; then no_repo_conflict="--finalize-script"
    elif $allow_existing_branch; then no_repo_conflict="--allow-existing-branch"
    elif $require_services; then no_repo_conflict="--require-services"
    fi
    if [[ -n "$no_repo_conflict" ]]; then
        echo "Error: --no-repo cannot be combined with $no_repo_conflict: it" >&2
        echo "presupposes a repository or commits, and a --no-repo run has neither." >&2
        exit 1
    fi
    if (( $# != 1 )); then
        echo "Usage: fork-sandbox.sh [options] --no-repo <handoff-file>" >&2
        echo "(--no-repo takes the handoff alone; a project path is a usage error.)" >&2
        exit 1
    fi
    project_path=""
    handoff_file="$1"
else
project_path="${1:?Usage: fork-sandbox.sh [options] <project-path> <handoff-file>}"
handoff_file="${2:?Usage: fork-sandbox.sh [options] <project-path> <handoff-file>}"
fi

# --preset: agents and a pipeline in a machine-local file, compiled onto the
# same variables the flags above set, BEFORE any validation below runs. A
# preset value therefore passes through exactly the checks the equivalent
# flag would -- alias resolution, harness rules, the --k8s refusals -- and an
# explicit flag overrides its preset counterpart key by key. The file format
# and the flag mapping are documented in docs/presets.md.
# Remove the staged preset bytes, if any. The mv into the run dir at launch
# is the other way out of this path; after that move the path is gone and
# rm -f is a no-op.
preset_stage_cleanup() {
    if [[ -n "${preset_staged_bytes:-}" ]]; then
        rm -f -- "$preset_staged_bytes"
        preset_staged_bytes=""
    fi
}
# No preset at all is the trivially legacy-shaped case: flags alone can only
# ever describe one code seat plus at most one review loop and one maintain
# loop, so there is no composed shape to detect without a preset's pipeline:
# list to inspect.
preset_is_legacy_shaped=true
preset_step_count=0
# A preset with no code step and no fix seat: review, maintain, or review
# then maintain, each run once over --checkout, as --review-only does.
preset_read_only=false
preset_ro_review=false
# A read-only pipeline of any other shape (several review/maintain steps, or
# a maintain step before a review): it runs as a composed pipeline in
# read-only mode rather than through the single-review/single-maintain seats.
preset_ro_multi=false
# Whether --review-only itself was given, before a read-only preset sets it.
review_only_flag="$review_only"
# --k8s --harness codex[/<model>] [--model M], with no preset: a cluster
# codex run only exists as a composed run (its per-run proxy holds the
# token), so this is translated into a one-step composed pipeline -- one
# code step, codex with model M -- the same document an inline one-step
# codex --pipeline compiles to, but naming M verbatim (a full model slug
# the spec grammar has no letters for). From here it runs the --preset path
# unchanged, so every flag reaches it exactly as it would a composed codex
# run, and every flag a composed run refuses is refused below by name.
# --codex-args is left untranslated: the --k8s block's own refusal of it
# names the flag's real problem (no route on any --k8s run).
preset_synth_doc=""
if [[ "$k8s_mode" == true && "$harness_given" == true && -z "$preset_name" \
    && -z "$pipeline_spec" && -z "$codex_extra_args" \
    && ( "$harness_spec" == codex || "$harness_spec" == codex/* ) ]]; then
    k8s_codex_model=""
    [[ "$harness_spec" == codex/* ]] && k8s_codex_model="${harness_spec#codex/}"
    if [[ "$model_given" == true ]]; then
        if [[ -n "$k8s_codex_model" && "$k8s_codex_model" != "$model_option" ]]; then
            echo "Error: --harness $harness_spec and --model $model_option name two" >&2
            echo "different models; give the model once." >&2
            exit 1
        fi
        k8s_codex_model="$model_option"
    fi
    k8s_codex_refused=""
    if [[ -n "$review_loop_arg" ]]; then k8s_codex_refused="--review-loop"
    elif [[ -n "$review_model" ]]; then k8s_codex_refused="--review-model"
    elif [[ "$review_harness_given" == true ]]; then k8s_codex_refused="--review-harness"
    elif [[ -n "$maintainer_loop_arg" ]]; then k8s_codex_refused="--maintainer-loop"
    elif [[ -n "$maintainer_model" ]]; then k8s_codex_refused="--maintainer-model"
    elif [[ "$maintainer_harness_given" == true ]]; then k8s_codex_refused="--maintainer-harness"
    elif [[ "$review_only" == true ]]; then k8s_codex_refused="--review-only"
    elif [[ -n "$claude_extra_args" ]]; then k8s_codex_refused="--claude-args"
    elif [[ -n "$effort_arg" ]]; then k8s_codex_refused="--effort"
    elif [[ -n "$pi_extra_args" ]]; then k8s_codex_refused="--pi-args"
    elif [[ -n "$session_state" ]]; then k8s_codex_refused="--session-state"
    elif [[ -n "$resume_session" ]]; then k8s_codex_refused="--resume-session"
    elif [[ -n "$session_id_arg" ]]; then k8s_codex_refused="--session-id"
    fi
    if [[ -n "$k8s_codex_refused" ]]; then
        echo "Error: $k8s_codex_refused cannot be combined with --k8s --harness codex." >&2
        echo "A cluster codex run is a one-step composed pipeline (a single codex" >&2
        echo "code step), and a composed run has no seat for that flag." >&2
        exit 1
    fi
    preset_synth_doc="$(jq -n --arg model "$k8s_codex_model" '{
        agents: {coder: ({harness: "codex"} + (if $model == "" then {} else {model: $model} end))},
        pipeline: [{action: "code", agent: "coder"}]}')"
    preset_name="k8s-harness-codex"
    preset_label="--k8s --harness codex"
    harness_spec="claude"
    harness_given=false
    model_option=""
    model_given=false
    unset k8s_codex_model k8s_codex_refused
fi
# --k8s --harness claude[/<model>] with no preset, and either a review loop
# on a harness other than pi or a maintainer loop: the single-leg cluster
# path's pod review loop runs pi only and has no maintainer tier, but a
# composed run seats claude (and pi and codex) review, maintain and fix
# legs in the pod through the shared runner. So, like --k8s --harness
# codex above, this is translated into the composed pipeline the local
# path would run from the same flags: a claude code step on --model; a
# review step (--review-loop N) on --review-harness, defaulting to the
# implement harness, with --review-model, defaulting to --model when no
# --review-harness was given (the local review seat's own fallback); a
# maintain step (--maintainer-loop K) on --maintainer-harness, defaulting
# to the implement harness, with the required --maintainer-model. No
# fix_agent: each loop's fix legs default to the code step's agent, the
# seat the local path's fix legs run on. --effort lands on the code
# agent's claude-args, which is where the local path puts it (the code and
# fix legs, never a review or maintainer leg). --session-state and friends
# pass through untouched: a composed run wires them into its step-1
# claude code seat. A claude run with a pi reviewer and no maintainer loop
# is not translated: it keeps the single-leg path.
#
# Left untranslated, so the refusal that names the flag's real problem
# fires further down: --claude-args (no route on any --k8s run),
# --review-only (no review loop to run beside it), and an agy seat (no
# agy on the cluster).
k8s_claude_rh="claude"
[[ "$review_harness_given" == true ]] && k8s_claude_rh="${review_harness_spec%%/*}"
k8s_claude_mh="claude"
[[ "$maintainer_harness_given" == true ]] && k8s_claude_mh="${maintainer_harness_spec%%/*}"
if [[ "$k8s_mode" == true && "$harness_given" == true && -z "$preset_name" \
    && -z "$pipeline_spec" && -z "$claude_extra_args" && "$review_only" != true \
    && ( "$harness_spec" == claude || "$harness_spec" == claude/* ) \
    && "$k8s_claude_rh" != agy && "$k8s_claude_mh" != agy ]] \
    && { [[ -n "$review_loop_arg" && "$k8s_claude_rh" != pi && "$k8s_claude_rh" != pi-local ]] \
        || [[ -n "$maintainer_loop_arg" ]]; }; then
    k8s_claude_refused=""
    if [[ -n "$pi_extra_args" ]]; then k8s_claude_refused="--pi-args"
    elif [[ "$refresh_at_given" == true ]]; then k8s_claude_refused="--refresh-at"
    elif [[ -n "$refresh_max_arg" ]]; then k8s_claude_refused="--refresh-max"
    fi
    if [[ -n "$k8s_claude_refused" ]]; then
        echo "Error: $k8s_claude_refused cannot be combined with --k8s --harness claude" >&2
        echo "and a non-pi --review-harness or a --maintainer-loop. That run is a" >&2
        echo "composed pipeline (a claude code step, then its review and maintain" >&2
        echo "steps), and a composed --k8s run has no seat for that flag." >&2
        exit 1
    fi
    # The code seat's model: the combined form or --model, given once.
    k8s_claude_model=""
    [[ "$harness_spec" == claude/* ]] && k8s_claude_model="${harness_spec#claude/}"
    if [[ "$model_given" == true ]]; then
        if [[ -n "$k8s_claude_model" ]]; then
            echo "Error: combined harness model '$k8s_claude_model' conflicts with" >&2
            echo "--model '$model_option'. Drop one of the two model values." >&2
            exit 1
        fi
        k8s_claude_model="$model_option"
    fi
    if [[ -z "$k8s_claude_model" ]]; then
        echo "Error: --k8s --harness claude needs --model. A local claude run" >&2
        echo "can fall back to the claude CLI's own default, but the pod's" >&2
        echo "entrypoint has no such fallback -- pass a Claude Code model" >&2
        echo "name, such as opus or sonnet." >&2
        exit 1
    fi
    # The same coherence and shape rules the local path applies to these
    # flags (further down, past the point this translation clears them).
    k8s_claude_review_model=""
    if [[ -n "$review_loop_arg" ]]; then
        if [[ ! "$review_loop_arg" =~ ^[1-9][0-9]*$ ]]; then
            echo "Error: --review-loop takes a positive integer — the maximum" >&2
            echo "number of review-then-fix iterations — not '$review_loop_arg'." >&2
            exit 1
        fi
        if [[ "$review_harness_given" == true ]]; then
            if [[ "$review_harness_spec" == */* ]]; then
                if [[ -n "$review_model" ]]; then
                    echo "Error: combined review-harness model '${review_harness_spec#*/}'" >&2
                    echo "conflicts with --review-model '$review_model'. Drop one of the two" >&2
                    echo "model values." >&2
                    exit 1
                fi
                k8s_claude_review_model="${review_harness_spec#*/}"
            else
                k8s_claude_review_model="$review_model"
            fi
            if [[ "$k8s_claude_rh" == pi && -z "$k8s_claude_review_model" ]]; then
                echo "Error: --review-harness pi needs a model, either in the combined" >&2
                echo "harness/model form (--review-harness pi/moonshotai/kimi-k3) or via" >&2
                echo "--review-model. There is no default." >&2
                exit 1
            fi
        else
            k8s_claude_review_model="${review_model:-$k8s_claude_model}"
        fi
    elif [[ -n "$review_model" ]]; then
        echo "Error: --review-model only applies to review legs and requires" >&2
        echo "--review-loop." >&2
        exit 1
    elif [[ "$review_harness_given" == true ]]; then
        echo "Error: --review-harness only applies to review legs and requires" >&2
        echo "--review-loop." >&2
        exit 1
    fi
    k8s_claude_mnt_model=""
    if [[ -n "$maintainer_loop_arg" ]]; then
        if [[ ! "$maintainer_loop_arg" =~ ^[1-9][0-9]*$ ]]; then
            echo "Error: --maintainer-loop takes a positive integer — the maximum" >&2
            echo "number of maintainer-then-fix iterations — not '$maintainer_loop_arg'." >&2
            exit 1
        fi
        k8s_claude_mnt_model="$maintainer_model"
        if [[ "$maintainer_harness_given" == true && "$maintainer_harness_spec" == */* ]]; then
            if [[ -n "$maintainer_model" ]]; then
                echo "Error: combined maintainer-harness model '${maintainer_harness_spec#*/}'" >&2
                echo "conflicts with --maintainer-model '$maintainer_model'. Drop one of" >&2
                echo "the two model values." >&2
                exit 1
            fi
            k8s_claude_mnt_model="${maintainer_harness_spec#*/}"
        fi
        if [[ -z "$k8s_claude_mnt_model" ]]; then
            echo "Error: --maintainer-loop needs a model for its legs -- either" >&2
            echo "--maintainer-model, or in the combined harness/model form" >&2
            echo "(--maintainer-harness pi/moonshotai/kimi-k3). Unlike --review-model" >&2
            echo "there is no default: the maintainer's verdict is the run's last" >&2
            echo "word, so it must come from a model you named." >&2
            exit 1
        fi
    elif [[ -n "$maintainer_model" ]]; then
        echo "Error: --maintainer-model only applies to maintainer legs and requires" >&2
        echo "--maintainer-loop." >&2
        exit 1
    elif [[ "$maintainer_harness_given" == true ]]; then
        echo "Error: --maintainer-harness only applies to maintainer legs and requires" >&2
        echo "--maintainer-loop." >&2
        exit 1
    fi
    preset_synth_doc="$(jq -n \
        --arg model "$k8s_claude_model" --arg effort "$effort_arg" \
        --arg rloop "$review_loop_arg" --arg rh "$k8s_claude_rh" \
        --arg rmodel "$k8s_claude_review_model" \
        --arg mloop "$maintainer_loop_arg" --arg mh "$k8s_claude_mh" \
        --arg mmodel "$k8s_claude_mnt_model" '
        def seat($h; $m): {harness: $h} + (if $m == "" then {} else {model: $m} end);
        {agents: ({coder: ({harness: "claude", model: $model}
                    + (if $effort == "" then {} else {"claude-args": ("--effort " + $effort)} end))}
                + (if $rloop == "" then {} else {reviewer: seat($rh; $rmodel)} end)
                + (if $mloop == "" then {} else {maintainer: seat($mh; $mmodel)} end)),
         pipeline: ([{action: "code", agent: "coder"}]
                + (if $rloop == "" then [] else
                    [{action: "review", agent: "reviewer", repeat: ($rloop | tonumber)}] end)
                + (if $mloop == "" then [] else
                    [{action: "maintain", agent: "maintainer", repeat: ($mloop | tonumber)}] end))}')"
    preset_name="k8s-harness-claude"
    preset_label="--k8s --harness claude"
    harness_spec="claude"
    harness_given=false
    model_option=""
    model_given=false
    review_loop_arg=""
    review_model=""
    review_harness_spec=""
    review_harness_given=false
    maintainer_loop_arg=""
    maintainer_model=""
    maintainer_harness_spec=""
    maintainer_harness_given=false
    effort_arg=""
    unset k8s_claude_model k8s_claude_review_model k8s_claude_mnt_model k8s_claude_refused
fi
unset k8s_claude_rh k8s_claude_mh
# --pipeline is a preset written inline in the composition-name grammar: it
# is compiled to a preset document and from there runs the --preset path
# unchanged, named by its spec.
if [[ -n "$pipeline_spec" ]]; then
    if [[ -n "$preset_name" ]]; then
        echo "Error: --pipeline and --preset are mutually exclusive; each" >&2
        echo "names the whole pipeline." >&2
        exit 1
    fi
    preset_name="$pipeline_spec"
    preset_label="--pipeline"
fi
if [[ -n "$preset_name" && -z "$pipeline_spec" && -z "$preset_synth_doc" ]]; then
    preset_dir="${FORK_SANDBOX_PRESETS_DIR:-$config_dir/presets}"
    # The same single-path-component rule discoverer ids follow: with no
    # slash and no leading dot, the name cannot climb out of the presets
    # directory.
    if [[ ! "$preset_name" =~ ^[a-z0-9][a-z0-9_-]*$ ]]; then
        echo "Error: --preset takes a name matching ^[a-z0-9][a-z0-9_-]*\$," >&2
        echo "not '$preset_name'. The name selects" >&2
        echo "$(display_config_path "$preset_dir")/<name>.yaml and is never" >&2
        echo "a path of its own." >&2
        exit 1
    fi
    preset_file="$preset_dir/$preset_name.yaml"
    # A name with no file that parses as a --pipeline spec runs as one, so
    # a composition name works whether or not its file exists; a file
    # always wins.
    if [[ ! -f "$preset_file" ]] \
        && python3 "$script_dir/fork-sandbox-pipeline-spec.py" "$preset_name" \
            >/dev/null 2>&1; then
        echo "fork-sandbox: no preset file '$preset_name'; running it as --pipeline $preset_name" >&2
        pipeline_spec="$preset_name"
        preset_file=""
        preset_label="--pipeline"
    elif [[ ! -f "$preset_file" ]]; then
        echo "Error: no preset '$preset_name' at $(display_config_path "$preset_file")." >&2
        if [[ -d "$preset_dir" ]]; then
            preset_available=""
            for preset_f in "$preset_dir"/*.yaml; do
                [[ -e "$preset_f" ]] || continue
                preset_f="$(basename "$preset_f" .yaml)"
                preset_available+="  $preset_f"$'\n'
            done
            if [[ -n "$preset_available" ]]; then
                echo "Available presets:" >&2
                printf '%s' "$preset_available" >&2
            else
                echo "The presets directory exists but holds no .yaml file." >&2
            fi
        else
            echo "There is no presets directory yet; create it and see" >&2
            echo "docs/presets.md for the file format." >&2
        fi
        exit 1
    else
        preset_label="$(display_config_path "$preset_file")"
    fi
fi
if [[ -n "$preset_name" ]]; then
    # ---- parse ----
    # The file is YAML, and everything about the FILE -- validity, the
    # schema, the repeat-loop pipeline structure, the engine-shape rules --
    # lives in the parser beside this script, which emits the result as
    # tab-separated lines (its header documents the contract). This side
    # only compiles those lines onto the flag variables.
    declare -A preset_agent_harness=()
    declare -A preset_agent_model=()
    declare -A preset_agent_cargs=()
    declare -A preset_agent_pargs=()
    declare -A preset_agent_xargs=()
    declare -A preset_agent_yargs=()
    declare -A preset_agent_endpoint=()
    declare -A preset_agent_network=()
    # The parser's step-indexed emit format lands here first, 1-based by
    # pipeline order (see fork-sandbox-preset-parse.py's header comment for
    # the wire format). A legacy-shaped pipeline (one code step, then at
    # most one review, then at most one maintain, in that order) is
    # translated below into the preset_impl_*/preset_review_*/
    # preset_maintain_* scalars the existing flag-compile block already
    # consumes unchanged; a composed pipeline skips that block entirely and
    # runs through the walker's own arbitrary-step-list walk instead (see
    # the walker's header comment further down) -- refused only under
    # --k8s, which still only accepts a legacy-shaped pipeline.
    preset_step_count=0
    declare -a preset_step_action=()
    declare -a preset_step_agent=()
    declare -a preset_step_repeat=()
    declare -a preset_step_refresh_at=()
    declare -a preset_step_refresh_max=()
    declare -a preset_step_max=()
    declare -a preset_step_fix_default=()
    declare -a preset_step_fix_agent=()
    declare -a preset_step_fix_seat=()
    declare -a preset_step_fix_harness=()
    declare -a preset_step_fix_model=()
    declare -a preset_step_fix_repeat=()
    declare -a preset_step_fix_network=()
    declare -a preset_step_fix_args=()
    preset_impl_agent=""
    preset_impl_refresh_at=""
    preset_impl_refresh_max=""
    preset_impl_repeat=1
    preset_review_agent=""
    preset_review_max=""
    preset_review_fix_default=""
    preset_review_fix_name=""
    preset_review_fix_harness=""
    preset_review_fix_model=""
    preset_review_fix_repeat=1
    preset_review_fix_network=""
    preset_review_fix_args=""
    preset_maintain_agent=""
    preset_maintain_max=""
    preset_maintain_fix_default=""
    preset_maintain_fix_name=""
    preset_maintain_fix_harness=""
    preset_maintain_fix_model=""
    preset_maintain_fix_repeat=1
    preset_maintain_fix_network=""
    preset_maintain_fix_args=""

    # Stage the definition's bytes before parsing, so the parser, the
    # hash and the run dir's copy all describe that one staged file, the
    # live file's single read: launch resolves the backend, the harness
    # and the clone's base for a while yet, and a preset edit in that
    # window -- the edit this provenance exists around -- must not change
    # what the recorded sha256 identifies. The parser takes its <file>
    # argument only to open it (every message addresses the separate
    # <name> and <label>), so handing it the staged copy instead of the
    # live file is behaviour-identical, and the hash, the archived copy
    # and the parsed definition are one document.
    preset_staged_bytes="$(mktemp "${TMPDIR:-/tmp}/claude-fork-sandbox-preset.XXXXXX")"
    # A failed launch before the run dir exists never reaches the later
    # trap; this one removes the staged bytes on any such exit. run_cleanup
    # does the same for the endings that do reach it.
    trap preset_stage_cleanup EXIT
    if [[ -n "$pipeline_spec" ]]; then
        # The compiler writes its own error to stderr on failure.
        python3 "$script_dir/fork-sandbox-pipeline-spec.py" "$pipeline_spec" \
            > "$preset_staged_bytes" || exit 1
    elif [[ -n "$preset_synth_doc" ]]; then
        printf '%s\n' "$preset_synth_doc" > "$preset_staged_bytes"
    else
        cp -- "$preset_file" "$preset_staged_bytes"
    fi
    preset_sha256="$(sha256sum -- "$preset_staged_bytes" | cut -d' ' -f1)"
    # --review-only over a preset keeps only its review and maintain steps.
    preset_parse_args=()
    [[ "$review_only" == true ]] && preset_parse_args=(--drop-code)
    # The parser already wrote its error to stderr when this fails.
    if ! preset_tsv="$(python3 "$script_dir/fork-sandbox-preset-parse.py" \
        "${preset_parse_args[@]}" \
        "$preset_staged_bytes" "$preset_name" "$preset_label")"; then
        exit 1
    fi
    while IFS=$'\t' read -r preset_f1 preset_f2 preset_f3 preset_f4; do
        [[ -n "$preset_f1" ]] || continue
        case "$preset_f1" in
            agent)
                case "$preset_f3" in
                    harness) preset_agent_harness[$preset_f2]="$preset_f4" ;;
                    model) preset_agent_model[$preset_f2]="$preset_f4" ;;
                    claude_args) preset_agent_cargs[$preset_f2]="$preset_f4" ;;
                    pi_args) preset_agent_pargs[$preset_f2]="$preset_f4" ;;
                    codex_args) preset_agent_xargs[$preset_f2]="$preset_f4" ;;
                    agy_args) preset_agent_yargs[$preset_f2]="$preset_f4" ;;
                    endpoint) preset_agent_endpoint[$preset_f2]="$preset_f4" ;;
                    network) preset_agent_network[$preset_f2]="$preset_f4" ;;
                esac
                ;;
            pipeline)
                case "$preset_f2" in
                    steps) preset_step_count="$preset_f3" ;;
                    readonly) preset_read_only=true ;;
                esac
                ;;
            step)
                preset_step_k="$preset_f2"
                case "$preset_f3" in
                    action) preset_step_action[preset_step_k]="$preset_f4" ;;
                    agent) preset_step_agent[preset_step_k]="$preset_f4" ;;
                    repeat) preset_step_repeat[preset_step_k]="$preset_f4" ;;
                    refresh_at) preset_step_refresh_at[preset_step_k]="$preset_f4" ;;
                    refresh_max) preset_step_refresh_max[preset_step_k]="$preset_f4" ;;
                    max) preset_step_max[preset_step_k]="$preset_f4" ;;
                    fix_default) preset_step_fix_default[preset_step_k]="$preset_f4" ;;
                    fix_agent) preset_step_fix_agent[preset_step_k]="$preset_f4" ;;
                    fix_seat) preset_step_fix_seat[preset_step_k]="$preset_f4" ;;
                    fix_harness) preset_step_fix_harness[preset_step_k]="$preset_f4" ;;
                    fix_model) preset_step_fix_model[preset_step_k]="$preset_f4" ;;
                    fix_repeat) preset_step_fix_repeat[preset_step_k]="$preset_f4" ;;
                    fix_network) preset_step_fix_network[preset_step_k]="$preset_f4" ;;
                    fix_args) preset_step_fix_args[preset_step_k]="$preset_f4" ;;
                esac
                ;;
            warn)
                echo "Warning: preset '$preset_name': $preset_f2" >&2
                ;;
        esac
    done <<< "$preset_tsv"

    # The pipeline's own first code step, by action rather than by position
    # (step 1 may be a review or plan step -- see fork-sandbox-preset-
    # parse.py's own first_code_agent scan, which this mirrors): the one
    # seat --session-state can wire into for a composed preset, and only
    # when it is step 1 (refused below otherwise). Empty when the pipeline
    # has no code step at all.
    preset_session_step_idx=""
    preset_session_step_agent=""
    for ((preset_sess_k = 1; preset_sess_k <= preset_step_count; preset_sess_k++)); do
        if [[ "${preset_step_action[$preset_sess_k]}" == code ]]; then
            preset_session_step_idx=$preset_sess_k
            preset_session_step_agent="${preset_step_agent[$preset_sess_k]}"
            break
        fi
    done
    unset preset_sess_k

    # A pipeline shaped exactly like the fixed skeleton this replaces (one
    # code step, then at most one review step, then at most one maintain
    # step, in that order) still drives the existing flag-compile block
    # and the existing loop drivers unchanged, via the preset_impl_*/
    # preset_review_*/preset_maintain_* scalars translated here. Anything
    # else -- any other order, any repeated kind, any count -- is a
    # composed pipeline: it has no single review/maintain seat for a flag
    # to override, so compiling flags into it would either be ambiguous or
    # silently pick a step, and it skips this translation instead. It runs
    # through the walker's own arbitrary-step-list walk unchanged.
    preset_is_legacy_shaped=false
    if [[ "$preset_read_only" == true ]]; then
        # Review, maintain, or review then maintain keep the fixed seats;
        # any other read-only shape is composed, in read-only mode.
        if (( preset_step_count == 1 )) \
            || { (( preset_step_count == 2 )) \
                && [[ "${preset_step_action[1]}" == review \
                    && "${preset_step_action[2]}" == maintain ]]; }; then
            preset_is_legacy_shaped=true
        else
            preset_ro_multi=true
            preset_read_only=false
        fi
    elif (( preset_step_count == 1 )) && [[ "${preset_step_action[1]}" == code ]]; then
        preset_is_legacy_shaped=true
    elif (( preset_step_count == 2 )) && [[ "${preset_step_action[1]}" == code ]] \
        && [[ "${preset_step_action[2]}" == review || "${preset_step_action[2]}" == maintain ]]; then
        preset_is_legacy_shaped=true
    elif (( preset_step_count == 3 )) && [[ "${preset_step_action[1]}" == code ]] \
        && [[ "${preset_step_action[2]}" == review ]] \
        && [[ "${preset_step_action[3]}" == maintain ]]; then
        preset_is_legacy_shaped=true
    fi

    # The legacy --k8s path execs away to fork-sandbox-k8s.sh's own single-
    # leg skeleton, which has no maintainer tier at all (see the --k8s
    # block's refusal of --maintainer-loop with --harness pi, below) -- so a
    # legacy-shaped, non-read-only preset carrying a maintain step (2-step
    # code+maintain or 3-step code+review+maintain) cannot be honoured there.
    # On --k8s only, treat it as composed instead, exactly like any other
    # preset the legacy path cannot run. Its pod review loop runs pi only,
    # so a review step seated on any other harness goes composed too, where
    # the shared runner seats a claude (or codex) reviewer in the pod; a pi
    # reviewer keeps the legacy path. Codex seats also need the composed
    # proxy, including a Codex fix seat on a review step. Every check and build step keys off
    # preset_is_legacy_shaped, not a separate "on --k8s" bit, so flipping it
    # here -- before the legacy-only translation just below ever reads a
    # maintain step's agent into the scalar maintainer_loop_arg/
    # maintainer_harness_* flags -- is what makes the composed coherence
    # checks above the --k8s dispatch block (--harness/--maintainer-loop/etc
    # "cannot be combined with preset") apply to it too, the same as any
    # other composed preset. Local dispatch is untouched: preset_is_legacy_
    # shaped only changes here when k8s_mode is already true.
    #
    # The per-run caller inputs (--review-brief, --wake-reply,
    # --finalize-script) flip it the same way: the
    # legacy cluster path renders its own prompts in the pod and has no
    # runner to carry them, while the composed path renders every prompt
    # here and pushes the run dir, so a legacy-shaped spec carrying one runs
    # composed. Without one, a legacy-shaped --k8s run is unchanged.
    if [[ "$k8s_mode" == true && "$preset_is_legacy_shaped" == true ]] \
        && [[ -n "$review_brief_file" || "$wake_reply" == true \
              || -n "$finalize_script_file" ]]; then
        preset_is_legacy_shaped=false
    fi
    if [[ "$k8s_mode" == true && "$preset_is_legacy_shaped" == true ]]; then
        for ((preset_k8s_shape_k = 1; preset_k8s_shape_k <= preset_step_count; preset_k8s_shape_k++)); do
            preset_k8s_agent="${preset_step_agent[$preset_k8s_shape_k]}"
            if [[ ( "${preset_step_action[$preset_k8s_shape_k]}" == maintain \
                    && "$preset_read_only" != true ) \
                || ( "${preset_step_action[$preset_k8s_shape_k]}" == review \
                    && "$preset_read_only" != true \
                    && "${preset_agent_harness[$preset_k8s_agent]}" != pi \
                    && "${preset_agent_harness[$preset_k8s_agent]}" != pi-local ) \
                || "${preset_agent_harness[$preset_k8s_agent]}" == codex \
                || "${preset_step_fix_harness[$preset_k8s_shape_k]:-}" == codex ]]; then
                preset_is_legacy_shaped=false
                break
            fi
        done
    fi

    # --effort over a composed pipeline: the effort of every CODING seat --
    # each code and plan step's agent, and each review/maintain step's fix
    # seat (fix legs are code legs) -- never a review or maintain leg, which
    # keep their own arguments (an inline spec's high default). It lands in
    # those agents' own claude-args/agy-args, the per-seat route that already
    # reaches every leg an agent sits on the local and --k8s paths alike,
    # replacing any --effort the agent carried. A legacy-shaped pipeline
    # keeps the scalar route (effort_arg onto the code seat's arguments,
    # further down); this block clears effort_arg so nothing downstream
    # applies it a second time. Refused, naming the seat, where a coding seat
    # is on a harness with no effort (pi, codex), where a coding agent also
    # sits a review or maintain step (its review legs would change too), and
    # where the pipeline has no coding seat at all: never dropped silently.
    if [[ -n "$effort_arg" && "$preset_is_legacy_shaped" != true ]]; then
        declare -A pce_agents=()
        pce_refuse() {
            echo "Error: --effort cannot be combined with preset '$preset_name': $1" >&2
            shift
            local line
            for line in "$@"; do echo "$line" >&2; done
            exit 1
        }
        for ((pce_k = 1; pce_k <= preset_step_count; pce_k++)); do
            pce_agent="${preset_step_agent[$pce_k]}"
            case "${preset_step_action[$pce_k]}" in
                code|plan) pce_agents[$pce_agent]="step $pce_k (${preset_step_action[$pce_k]}, agent '$pce_agent')" ;;
                *)
                    if [[ "$preset_ro_multi" != true && -n "${preset_step_fix_seat[$pce_k]:-}" ]]; then
                        pce_fix="${preset_step_fix_seat[$pce_k]}"
                        [[ -n "${pce_agents[$pce_fix]:-}" ]] \
                            || pce_agents[$pce_fix]="step $pce_k's fix seat (agent '$pce_fix')"
                    fi
                    ;;
            esac
        done
        if (( ${#pce_agents[@]} == 0 )); then
            pce_refuse "it has no code or plan step" \
                "and no fix seat, so there is no coding leg for the effort to reach."
        fi
        for ((pce_k = 1; pce_k <= preset_step_count; pce_k++)); do
            pce_agent="${preset_step_agent[$pce_k]}"
            case "${preset_step_action[$pce_k]}" in
                review|maintain)
                    if [[ -n "${pce_agents[$pce_agent]:-}" ]]; then
                        pce_refuse "agent '$pce_agent'" \
                            "sits a coding seat and step $pce_k (${preset_step_action[$pce_k]}), and --effort sets" \
                            "coding legs only. Give the two seats separate agents."
                    fi
                    ;;
            esac
        done
        for pce_agent in "${!pce_agents[@]}"; do
            case "${preset_agent_harness[$pce_agent]}" in
                claude)
                    pce_args="$(sed -E 's/(^|[[:space:]])--effort(=|[[:space:]]+)[^[:space:]]+//g; s/^[[:space:]]+//' \
                        <<< "${preset_agent_cargs[$pce_agent]}")"
                    preset_agent_cargs[$pce_agent]="${pce_args:+$pce_args }--effort $effort_arg"
                    ;;
                agy)
                    # agy-args holds nothing but --effort: replace it outright.
                    preset_agent_yargs[$pce_agent]="--effort $effort_arg"
                    ;;
                *)
                    pce_refuse "${pce_agents[$pce_agent]}" \
                        "is a ${preset_agent_harness[$pce_agent]} seat, and --effort sets the claude CLI's or agy's" \
                        "effort, which a ${preset_agent_harness[$pce_agent]} seat never starts."
                    ;;
            esac
        done
        # Each fix seat's arguments were resolved by the parser from its
        # agent; refresh them from the agents just updated.
        for ((pce_k = 1; pce_k <= preset_step_count; pce_k++)); do
            pce_fix="${preset_step_fix_seat[$pce_k]:-}"
            [[ -n "$pce_fix" && -n "${pce_agents[$pce_fix]:-}" ]] || continue
            case "${preset_agent_harness[$pce_fix]}" in
                claude) preset_step_fix_args[pce_k]="${preset_agent_cargs[$pce_fix]}" ;;
                agy) preset_step_fix_args[pce_k]="${preset_agent_yargs[$pce_fix]}" ;;
            esac
        done
        effort_arg=""
        unset pce_k pce_agent pce_fix pce_args pce_agents
        unset -f pce_refuse
    elif [[ -n "$effort_arg" && "$harness_given" != true \
        && "${preset_step_action[1]:-}" == code ]]; then
        # Legacy-shaped: the scalar route below applies it, and refuses a
        # harness with no effort generically; name the seat here instead.
        pce_agent="${preset_step_agent[1]}"
        case "${preset_agent_harness[$pce_agent]}" in
            claude|agy) ;;
            *)
                echo "Error: --effort cannot be combined with preset '$preset_name': step 1" >&2
                echo "(code, agent '$pce_agent') is a ${preset_agent_harness[$pce_agent]} seat, and --effort sets the" >&2
                echo "claude CLI's or agy's effort, which a ${preset_agent_harness[$pce_agent]} seat never starts." >&2
                exit 1
                ;;
        esac
        unset pce_agent
    fi

    preset_ro_review=false
    if [[ "$preset_ro_multi" == true ]]; then
        # There is no single seat for a seat-override flag to land on, so
        # each is refused, the way a composed pipeline refuses them.
        ro_multi_flag=""
        if [[ -n "$review_loop_arg" ]]; then ro_multi_flag="--review-loop"
        elif [[ -n "$maintainer_loop_arg" ]]; then ro_multi_flag="--maintainer-loop"
        elif [[ -n "$review_model" ]]; then ro_multi_flag="--review-model"
        elif [[ "$review_harness_given" == true ]]; then ro_multi_flag="--review-harness"
        elif [[ -n "$maintainer_model" ]]; then ro_multi_flag="--maintainer-model"
        elif [[ "$maintainer_harness_given" == true ]]; then ro_multi_flag="--maintainer-harness"
        elif [[ "$model_given" == true ]]; then ro_multi_flag="--model"
        elif [[ "$harness_given" == true ]]; then ro_multi_flag="--harness"
        elif [[ -n "$claude_extra_args" ]]; then ro_multi_flag="--claude-args"
        elif [[ -n "$pi_extra_args" ]]; then ro_multi_flag="--pi-args"
        elif [[ -n "$codex_extra_args" ]]; then ro_multi_flag="--codex-args"
        fi
        if [[ -n "$ro_multi_flag" ]]; then
            echo "Error: $ro_multi_flag cannot be combined with preset '$preset_name':" >&2
            echo "it is a read-only pipeline of $preset_step_count steps, each seated by the" >&2
            echo "pipeline itself, so there is no single seat for the flag to land on." >&2
            echo "Edit the pipeline instead." >&2
            exit 1
        fi
        review_only=true
    elif [[ "$preset_read_only" == true ]]; then
        # The first step's agent takes the implement seat, which is where
        # the review-only leg runs; a maintain step also takes the maintain
        # seat, run once with no fix leg.
        review_only=true
        preset_impl_agent="${preset_step_agent[1]}"
        [[ "${preset_step_action[1]}" == review ]] && preset_ro_review=true
        for ((preset_k = 1; preset_k <= preset_step_count; preset_k++)); do
            if [[ "${preset_step_action[$preset_k]}" == maintain ]]; then
                preset_maintain_agent="${preset_step_agent[$preset_k]}"
                preset_maintain_max=1
                preset_maintain_fix_default=1
            fi
        done
        # Flags may override a seat the pipeline runs, never add a leg or
        # land on a seat nothing runs.
        if [[ -n "$maintainer_loop_arg" ]]; then
            echo "Error: preset '$preset_name' is read-only: each step runs once, so" >&2
            echo "--maintainer-loop has nothing to set." >&2
            exit 1
        fi
        if [[ -z "$preset_maintain_agent" ]] \
            && [[ -n "$maintainer_model" || "$maintainer_harness_given" == true ]]; then
            echo "Error: preset '$preset_name' is read-only and has no maintain step" >&2
            echo "for --maintainer-model/--maintainer-harness to seat." >&2
            exit 1
        fi
        if [[ "$preset_ro_review" != true ]] \
            && [[ "$model_given" == true || "$harness_given" == true ]]; then
            echo "Error: preset '$preset_name' is a read-only maintain step, which runs on" >&2
            echo "the maintainer seat: override it with --maintainer-model or" >&2
            echo "--maintainer-harness, not --model/--harness." >&2
            exit 1
        fi
        # --claude-args/--pi-args/--codex-args have no maintainer-seat route
        # the way --model/--harness do above (there is no --maintainer-args
        # flag): fs_build_sandbox_cmd splices them in only for the implement
        # prefix, which is phantom here, so silently accepting them would
        # either drop them without a word or, for a harness that does not
        # match the phantom seat's, fail later against that seat's harness
        # instead of naming the real problem.
        if [[ "$preset_ro_review" != true ]] \
            && { [[ -n "$claude_extra_args" ]] || [[ -n "$pi_extra_args" ]] \
                || [[ -n "$codex_extra_args" ]]; }; then
            echo "Error: preset '$preset_name' is a read-only maintain step, which runs on" >&2
            echo "the maintainer seat: --claude-args/--pi-args/--codex-args have no route" >&2
            echo "there to seat them on. Drop them." >&2
            exit 1
        fi
    elif [[ "$preset_is_legacy_shaped" == true ]]; then
        preset_impl_agent="${preset_step_agent[1]}"
        preset_impl_repeat="${preset_step_repeat[1]:-1}"
        preset_impl_refresh_at="${preset_step_refresh_at[1]:-}"
        preset_impl_refresh_max="${preset_step_refresh_max[1]:-}"
        for ((preset_k = 2; preset_k <= preset_step_count; preset_k++)); do
            case "${preset_step_action[$preset_k]}" in
                review)
                    preset_review_agent="${preset_step_agent[$preset_k]}"
                    preset_review_max="${preset_step_max[$preset_k]}"
                    preset_review_fix_default="${preset_step_fix_default[$preset_k]:-}"
                    preset_review_fix_name="${preset_step_fix_agent[$preset_k]:-}"
                    preset_review_fix_harness="${preset_step_fix_harness[$preset_k]}"
                    preset_review_fix_model="${preset_step_fix_model[$preset_k]}"
                    preset_review_fix_repeat="${preset_step_fix_repeat[$preset_k]}"
                    preset_review_fix_network="${preset_step_fix_network[$preset_k]}"
                    preset_review_fix_args="${preset_step_fix_args[$preset_k]:-}"
                    ;;
                maintain)
                    preset_maintain_agent="${preset_step_agent[$preset_k]}"
                    preset_maintain_max="${preset_step_max[$preset_k]}"
                    preset_maintain_fix_default="${preset_step_fix_default[$preset_k]:-}"
                    preset_maintain_fix_name="${preset_step_fix_agent[$preset_k]:-}"
                    preset_maintain_fix_harness="${preset_step_fix_harness[$preset_k]}"
                    preset_maintain_fix_model="${preset_step_fix_model[$preset_k]}"
                    preset_maintain_fix_repeat="${preset_step_fix_repeat[$preset_k]}"
                    preset_maintain_fix_args="${preset_step_fix_args[$preset_k]:-}"
                    preset_maintain_fix_network="${preset_step_fix_network[$preset_k]}"
                    ;;
            esac
        done
    fi

    # A legacy-shaped pipeline routes each agent's own extra arguments to
    # its own legs, as a composed one does: the code seat's to the code and
    # fix legs, a review step's agent's to that step's review legs, a
    # maintain step's agent's to its maintainer legs. A read-only pipeline
    # drops its code step, but a dropped coder that also sits a kept review
    # or maintain step keeps its arguments there, exactly as in a full run.
    # A read-only maintain-only pipeline has no implement leg at all
    # (phantom), so its first agent's arguments ride the maintainer leg
    # alone and never the implement seat.
    if [[ "$preset_is_legacy_shaped" == true ]]; then
        preset_impl_seat_phantom=false
        [[ "$preset_read_only" == true && "$preset_ro_review" != true ]] \
            && preset_impl_seat_phantom=true
    fi

    preset_seat_desc() {
        local agent="$1" h m
        h="${preset_agent_harness[$agent]}"
        m="${preset_agent_model[$agent]}"
        if [[ -n "$m" ]]; then
            printf '%s (%s/%s)' "$agent" "$h" "$m"
        else
            printf '%s (%s)' "$agent" "$h"
        fi
    }

    # An agent's own extra arguments, the one of claude_args/pi_args/
    # codex_args/agy_args that matches its own harness (the parser already refused
    # any other combination) -- used by the composed seat loop, its sweep
    # and --dry-run to pick a seat's value without hard-coding which
    # per-kind dict it lives in.
    preset_agent_args() {
        local agent="$1"
        case "${preset_agent_harness[$agent]}" in
            claude) printf '%s' "${preset_agent_cargs[$agent]}" ;;
            pi|pi-local) printf '%s' "${preset_agent_pargs[$agent]}" ;;
            codex) printf '%s' "${preset_agent_xargs[$agent]}" ;;
            agy) printf '%s' "${preset_agent_yargs[$agent]}" ;;
        esac
    }

    # The dry-run key suffix ("claude_args", "pi_args" or "codex_args") for
    # a harness value, pi-local folding to pi_args like every other seat
    # record does.
    preset_args_kind() {
        case "$1" in
            claude) printf 'claude_args' ;;
            pi|pi-local) printf 'pi_args' ;;
            codex) printf 'codex_args' ;;
            agy) printf 'agy_args' ;;
        esac
    }

    # A composed (non-legacy-shaped) pipeline has no single code/review/
    # maintain scalar to describe or compile flags into, so the summary
    # below and the whole flag-compile block only apply to a legacy-shaped
    # preset. A composed pipeline gets a step-count announcement instead
    # and runs through the walker unchanged; only --k8s still refuses it.
    if [[ "$preset_is_legacy_shaped" == true ]]; then
    # Announced before the compile below, so the picture of what the preset
    # says comes first and any "--x overrides ..." notes read against it.
    if [[ "$preset_read_only" == true ]]; then
        preset_summary="read-only"
        [[ "$preset_ro_review" == true ]] \
            && preset_summary+=", review $(preset_seat_desc "$preset_impl_agent")"
    else
        preset_summary="code $(preset_seat_desc "$preset_impl_agent")"
        [[ "$preset_impl_repeat" == "1" ]] || preset_summary+=" x$preset_impl_repeat"
    fi
    if [[ -n "$preset_review_agent" ]]; then
        preset_summary+=", review $(preset_seat_desc "$preset_review_agent") repeat=$preset_review_max"
        [[ -z "$preset_review_fix_name" ]] || preset_summary+=" fix=$preset_review_fix_name"
    fi
    if [[ -n "$preset_maintain_agent" ]]; then
        preset_summary+=", maintain $(preset_seat_desc "$preset_maintain_agent") repeat=$preset_maintain_max"
        [[ -z "$preset_maintain_fix_name" ]] || preset_summary+=" fix=$preset_maintain_fix_name"
    fi
    echo "fork-sandbox: preset '$preset_name' ($preset_label): $preset_summary" >&2

    # ---- compile, flags winning key by key ----
    # Snapshot what the FLAGS gave before any preset value lands, counting a
    # combined harness/model form as having given the model.
    preset_flag_model_given="$model_given"
    [[ "$harness_given" == true && "$harness_spec" == */* ]] && preset_flag_model_given=true
    preset_flag_review_model_given=false
    [[ -n "$review_model" ]] && preset_flag_review_model_given=true
    [[ "$review_harness_given" == true && "$review_harness_spec" == */* ]] \
        && preset_flag_review_model_given=true
    preset_flag_maintainer_model_given=false
    [[ -n "$maintainer_model" ]] && preset_flag_maintainer_model_given=true
    [[ "$maintainer_harness_given" == true && "$maintainer_harness_spec" == */* ]] \
        && preset_flag_maintainer_model_given=true

    preset_note() {
        echo "fork-sandbox: preset '$preset_name': $*" >&2
    }

    # The code seat. A flag that overrides the seat's harness orphans the
    # seat's model, extra arguments and repeat -- all tuned to the agent it
    # named -- so they are dropped together, said out loud, rather than
    # resolved against a harness they were never tuned for.
    preset_impl_overridden=false
    if [[ "$harness_given" == true ]]; then
        preset_impl_overridden=true
        preset_note "--harness overrides the code seat; the preset's model, arguments and repeat for it are not applied"
    else
        code_repeat="$preset_impl_repeat"
        harness_spec="${preset_agent_harness[$preset_impl_agent]}"
        harness_given=true
        if [[ -n "${preset_agent_model[$preset_impl_agent]}" ]]; then
            if [[ "$preset_flag_model_given" == true ]]; then
                preset_note "--model overrides the code seat's model"
            else
                model_option="${preset_agent_model[$preset_impl_agent]}"
                model_given=true
            fi
        fi
        if [[ -n "${preset_agent_network[$preset_impl_agent]}" ]]; then
            if [[ "$network_given" == true ]]; then
                preset_note "--network overrides the code seat's network"
            else
                network_arg="${preset_agent_network[$preset_impl_agent]}"
            fi
        fi
        if [[ "$preset_impl_seat_phantom" == true ]]; then
            : # nothing runs on the implement seat; its agent's arguments ride the maintainer leg
        elif [[ -n "${preset_agent_cargs[$preset_impl_agent]}" ]]; then
            if [[ -n "$claude_extra_args" ]]; then
                preset_note "--claude-args overrides the code seat's claude-args"
            else
                claude_extra_args="${preset_agent_cargs[$preset_impl_agent]}"
            fi
        fi
        if [[ "$preset_impl_seat_phantom" != true && -n "${preset_agent_pargs[$preset_impl_agent]}" ]]; then
            if [[ -n "$pi_extra_args" ]]; then
                preset_note "--pi-args overrides the code seat's pi-args"
            else
                pi_extra_args="${preset_agent_pargs[$preset_impl_agent]}"
            fi
        fi
        if [[ "$preset_impl_seat_phantom" != true && -n "${preset_agent_xargs[$preset_impl_agent]}" ]]; then
            if [[ -n "$codex_extra_args" ]]; then
                preset_note "--codex-args overrides the code seat's codex-args"
            else
                codex_extra_args="${preset_agent_xargs[$preset_impl_agent]}"
            fi
        fi
        # agy-args holds only --effort, so --effort is the flag that
        # overrides it (where agy_extra_args is finalized, below).
        if [[ "$preset_impl_seat_phantom" != true && -n "${preset_agent_yargs[$preset_impl_agent]}" ]]; then
            agy_extra_args="${preset_agent_yargs[$preset_impl_agent]}"
        fi
    fi

    # The code seat's endpoint, landing in the same variable --endpoint
    # sets, before any validation below runs. Unlike the seat's model,
    # arguments and repeat it survives a --harness override: which named
    # proxy endpoint the pod talks to is a fact about this run's cluster,
    # not about the agent the preset named. An explicit flag beats the key,
    # the same key-by-key rule, announced on stderr.
    if [[ -n "${preset_agent_endpoint[$preset_impl_agent]}" ]]; then
        if [[ -n "$k8s_endpoint" ]]; then
            preset_note "--endpoint overrides the code seat's endpoint"
        else
            k8s_endpoint="${preset_agent_endpoint[$preset_impl_agent]}"
        fi
    fi

    # The refresh keys ride the code step, and refresh is claude-only. The
    # parser already refused a preset that pairs them with its own
    # non-claude code harness, so a non-claude harness here means a FLAG
    # moved the seat -- the keys are merely dropped, with a note: the
    # override is the caller's, the pairing was not.
    preset_eff_harness="${harness_spec%%/*}"
    if [[ -n "$preset_impl_refresh_at" || -n "$preset_impl_refresh_max" ]]; then
        if [[ "$preset_eff_harness" != "claude" ]]; then
            preset_note "the code seat's harness is '$preset_eff_harness' after flag overrides, so the preset's refresh keys are not applied (refresh is claude-only)"
        else
            if [[ -n "$preset_impl_refresh_at" ]]; then
                if [[ "$refresh_at_given" == true ]]; then
                    preset_note "--refresh-at overrides the code step's refresh-at"
                else
                    refresh_at_arg="$preset_impl_refresh_at"
                    refresh_at_given=true
                fi
            fi
            if [[ -n "$preset_impl_refresh_max" ]]; then
                if [[ -n "$refresh_max_arg" ]]; then
                    preset_note "--refresh-max overrides the code step's refresh-max"
                else
                    refresh_max_arg="$preset_impl_refresh_max"
                fi
            fi
        fi
    fi

    # The review seat: the inner repeat loop. Findings return to in-loop
    # code steps on the code seat; the loop's final verdict is forwarded to
    # the maintain loop when one follows -- the same wiring the flags build.
    if [[ -n "$preset_review_agent" ]]; then
        if [[ -n "$review_loop_arg" ]]; then
            preset_note "--review-loop overrides the review loop's repeat"
        else
            review_loop_arg="$preset_review_max"
        fi
        if [[ "$review_harness_given" == true ]]; then
            preset_note "--review-harness overrides the review seat; the preset's reviewer model and arguments are not applied"
        else
            review_harness_spec="${preset_agent_harness[$preset_review_agent]}"
            review_harness_given=true
            if [[ -n "${preset_agent_model[$preset_review_agent]}" ]]; then
                if [[ "$preset_flag_review_model_given" == true ]]; then
                    preset_note "--review-model overrides the review seat's model"
                else
                    review_model="${preset_agent_model[$preset_review_agent]}"
                fi
            fi
            # There is no --review-network flag to defer to, so the
            # preset's key always takes effect here.
            if [[ -n "${preset_agent_network[$preset_review_agent]}" ]]; then
                review_network="${preset_agent_network[$preset_review_agent]}"
            fi
            review_extra_args="$(preset_agent_args "$preset_review_agent")"
        fi
        # This loop's fix seat. An explicit fix_agent is always honored as
        # the preset defines it -- no flag names a fix seat, so nothing
        # overrides it. The default (the code seat's agent) rides the
        # implement command wherever it ended up, and carries that agent's
        # repeat only while the seat itself is the preset's.
        if [[ "$preset_review_fix_default" == "1" ]]; then
            if [[ "$preset_impl_overridden" == true ]]; then
                [[ "$preset_review_fix_repeat" == "1" ]] || preset_note \
                    "--harness overrides the code seat, so its repeat is not applied to review fix legs either"
            else
                fix_repeat="$preset_review_fix_repeat"
            fi
        else
            fix_harness="$preset_review_fix_harness"
            fix_model="$preset_review_fix_model"
            fix_repeat="$preset_review_fix_repeat"
            fix_network="$preset_review_fix_network"
            # A named fix seat is a fresh build (fs_build_sandbox_cmd fxr),
            # not the implement command's fallback copy, so it needs its
            # resolved agent's own arguments passed to it explicitly, even
            # when that agent is also the implement seat's.
            fix_extra_args="$preset_review_fix_args"
            # Same permanent alias as --harness pi-local, expanded the same
            # way. There is no --fix-harness flag; a preset's fix_harness
            # key is the only route here.
            if [[ "$fix_harness" == "pi-local" ]]; then
                fix_harness="pi"
                fix_network="sealed"
            fi
        fi
    fi

    # The maintain seat: the outer repeat loop. Same shape, one level up.
    if [[ -n "$preset_maintain_agent" ]]; then
        if [[ -n "$maintainer_loop_arg" ]]; then
            preset_note "--maintainer-loop overrides the maintain loop's repeat"
        else
            maintainer_loop_arg="$preset_maintain_max"
        fi
        if [[ "$maintainer_harness_given" == true ]]; then
            preset_note "--maintainer-harness overrides the maintain seat; the preset's maintainer model and arguments are not applied"
        else
            maintainer_harness_spec="${preset_agent_harness[$preset_maintain_agent]}"
            maintainer_harness_given=true
            if [[ -n "${preset_agent_model[$preset_maintain_agent]}" ]]; then
                if [[ "$preset_flag_maintainer_model_given" == true ]]; then
                    preset_note "--maintainer-model overrides the maintain seat's model"
                else
                    maintainer_model="${preset_agent_model[$preset_maintain_agent]}"
                fi
            fi
            # There is no --maintainer-network flag to defer to, so the
            # preset's key always takes effect here.
            preset_mnt_nw="${preset_agent_network[$preset_maintain_agent]}"
            [[ -n "$preset_mnt_nw" ]] && maintainer_network="$preset_mnt_nw"
            mnt_extra_args="$(preset_agent_args "$preset_maintain_agent")"
        fi
        # The maintain loop's fix seat, same rules as the review loop's.
        if [[ "$preset_maintain_fix_default" == "1" ]]; then
            if [[ "$preset_impl_overridden" == true ]]; then
                [[ "$preset_maintain_fix_repeat" == "1" ]] || preset_note \
                    "--harness overrides the code seat, so its repeat is not applied to maintain fix legs either"
            else
                mntfix_repeat="$preset_maintain_fix_repeat"
            fi
        else
            mntfix_harness="$preset_maintain_fix_harness"
            mntfix_model="$preset_maintain_fix_model"
            mntfix_repeat="$preset_maintain_fix_repeat"
            mntfix_network="$preset_maintain_fix_network"
            # Same reasoning as the review loop's fix seat above: a named
            # fix seat always builds fresh, so it needs its resolved
            # agent's own arguments even when that agent is also the
            # implement seat's.
            mntfix_extra_args="$preset_maintain_fix_args"
            # Same permanent alias, expanded the same way. There is no
            # --mntfix-harness flag; a preset's fix_harness key on the
            # maintain seat is the only route here.
            if [[ "$mntfix_harness" == "pi-local" ]]; then
                mntfix_harness="pi"
                mntfix_network="sealed"
            fi
        fi
    fi
    else
        echo "fork-sandbox: preset '$preset_name' ($preset_label): composed pipeline, $preset_step_count steps$([[ "$preset_ro_multi" == true ]] && printf ', read-only')" >&2
    fi
fi

if [[ "$review_only" == true ]]; then
    mode=review-only
    if [[ -z "$checkout_ref" ]]; then
        if [[ "$review_only_flag" != true ]]; then
            echo "Error: preset '$preset_name' is read-only (no code step), so it" >&2
            echo "reviews an existing branch: name it with --checkout <ref>." >&2
        else
            echo "Error: --review-only requires --checkout <ref>." >&2
        fi
        exit 1
    fi
    if [[ -n "$review_model" || "$review_harness_given" == true || -n "$review_loop_arg" ]]; then
        echo "Error: --review-only runs one review leg; name its harness and model" >&2
        echo "with --harness/--model." >&2
        exit 1
    fi
    # A read-only pipeline seats its maintain step here itself.
    if [[ "$preset_read_only" != true ]] \
        && [[ -n "$maintainer_model" || "$maintainer_harness_given" == true || -n "$maintainer_loop_arg" ]]; then
        echo "Error: --review-only runs one review leg and has no coding leg" >&2
        echo "whose branch a maintainer would review -- --maintainer-loop and" >&2
        echo "its harness and model flags are not supported with --review-only." >&2
        exit 1
    fi
    if [[ "$code_repeat" != "1" ]]; then
        echo "Error: --review-only runs one review leg and no coding leg, so" >&2
        echo "the preset's repeat has nothing to repeat." >&2
        exit 1
    fi
    if [[ "$refresh_at_given" == true ]]; then
        echo "Error: --refresh-at is not supported with --review-only." >&2
        exit 1
    fi
    # The session store belongs to the coding conversation and nothing else
    # (see the resume splice further down, onto impl_sandbox_cmd alone) --
    # a review-only run has no coding leg, so these would be silently
    # ignored rather than resuming anything, if left unrefused.
    if [[ -n "$session_state" || -n "$resume_session" || -n "$session_id_arg" ]]; then
        echo "Error: --session-state, --resume-session and --session-id are not supported" >&2
        echo "with --review-only: there is no coding leg for a session to belong to." >&2
        exit 1
    fi
    if [[ "$k8s_mode" == true ]]; then
        echo "Error: --review-only is not supported with --k8s." >&2
        exit 1
    fi
fi

# Split only the harness prefix. pi model ids are commonly provider/model, so
# splitting every slash (or the last one) would corrupt the model that most
# needs the combined form.
if [[ "$harness_spec" == */* ]]; then
    harness="${harness_spec%%/*}"
    combined_model="${harness_spec#*/}"
else
    harness="$harness_spec"
fi

# --harness pi-local is a permanent, undocumented alias for
# --harness pi --network sealed, kept forever for compatibility. Expand it
# here, before validation, so nothing downstream ever sees "pi-local" as a
# harness value.
if [[ "$harness" == "pi-local" ]]; then
    if [[ "$network_given" == true && "$network_arg" != "sealed" ]]; then
        echo "Error: harness 'pi-local' is already sealed; --network can" >&2
        echo "only be 'sealed' or omitted, not '$network_arg'." >&2
        exit 1
    fi
    harness="pi"
    network_arg="sealed"
    harness_alias_pi_local=true
fi

case "$harness" in
    claude|pi|codex|agy) ;;
    *)
        echo "Error: --harness takes 'claude', 'pi', 'codex' or 'agy'," >&2
        echo "not '$harness'." >&2
        exit 1
        ;;
esac

# --review-harness takes the identical harness[/model] shape as --harness,
# split the identical way, for the identical reason (an OpenRouter model id
# such as moonshotai/kimi-k3 carries its own slash).
if [[ "$review_harness_given" == true ]]; then
    if [[ "$review_harness_spec" == */* ]]; then
        review_harness="${review_harness_spec%%/*}"
        review_combined_model="${review_harness_spec#*/}"
    else
        review_harness="$review_harness_spec"
    fi

    # --review-harness pi-local is the same permanent alias as --harness
    # pi-local, expanded the same way: there is no --review-network flag,
    # so this remains the only way to seat a sealed review leg.
    if [[ "$review_harness" == "pi-local" ]]; then
        review_harness="pi"
        review_network="sealed"
    fi

    case "$review_harness" in
        claude|pi|codex|agy) ;;
        *)
            echo "Error: --review-harness takes 'claude', 'pi', 'codex'" >&2
            echo "or 'agy', not '$review_harness'." >&2
            exit 1
            ;;
    esac
fi

# --maintainer-harness takes the identical harness[/model] shape as
# --harness and --review-harness, split the identical way for the identical
# reason.
if [[ "$maintainer_harness_given" == true ]]; then
    if [[ "$maintainer_harness_spec" == */* ]]; then
        maintainer_harness="${maintainer_harness_spec%%/*}"
        maintainer_combined_model="${maintainer_harness_spec#*/}"
    else
        maintainer_harness="$maintainer_harness_spec"
    fi

    # --maintainer-harness pi-local is the same permanent alias, expanded the
    # same way. There is no --maintainer-network flag, so this remains the
    # only way to seat a sealed maintainer leg.
    if [[ "$maintainer_harness" == "pi-local" ]]; then
        maintainer_harness="pi"
        maintainer_network="sealed"
    fi

    case "$maintainer_harness" in
        claude|pi|codex|agy) ;;
        *)
            echo "Error: --maintainer-harness takes 'claude', 'pi'," >&2
            echo "'codex' or 'agy', not '$maintainer_harness'." >&2
            exit 1
            ;;
    esac
fi

# agy is a local-only harness this round: its key rides a per-harness env
# file on this machine, and the cluster path has neither the binary nor the
# proxy for it yet. Refused for any seat that names it, before anything is
# submitted, rather than letting a pod fail on an unknown harness.
fs_refuse_agy_k8s() {
    echo "Error: --harness agy is not supported with --k8s. The Antigravity" >&2
    echo "CLI runs in local sandboxes only for now; the cluster has no agy" >&2
    echo "image or Gemini key proxy. Drop --k8s, or seat the run on another" >&2
    echo "harness." >&2
    exit 1
}
if [[ "$k8s_mode" == true ]]; then
    for k8s_agy_h in "$harness" "${review_harness:-}" "${maintainer_harness:-}"; do
        [[ "$k8s_agy_h" == agy ]] && fs_refuse_agy_k8s
    done
    unset k8s_agy_h
fi

# pi is the cluster path's default harness (see the --k8s block below,
# which also accepts --harness claude), so --k8s defaults to it rather than
# making an operator type --harness pi on the one flag whose whole purpose
# is being the front door.
# This has to run before the harness/model validation just below -- the
# pi-needs-model check in particular -- so every downstream check sees the
# harness this run will actually use, instead of the still-"claude" value a
# bare --k8s would otherwise have at validation time. Nothing here becomes
# ambiguous once another harness lands on the cluster path: pi simply stays
# the established default.
if [[ "$k8s_mode" == true && "$harness_given" != true ]]; then
    harness="pi"
fi

if [[ -n "$effort_arg" && "$harness" != claude && "$harness" != agy ]]; then
    echo "Error: --effort sets the claude CLI's or agy's effort, which a $harness" >&2
    echo "run never starts. Drop it, or use --harness claude or agy." >&2
    exit 1
fi

# The implement leg's resolved network value, set here (before the model
# checks just below, which must already know whether this is a sealed pi
# run) rather than beside the --k8s dispatch further down.
network="$network_arg"

if [[ -n "$combined_model" && "$model_given" == true ]]; then
    echo "Error: combined harness model '$combined_model' conflicts with" >&2
    echo "--model '$model_option'. Drop one of the two model values." >&2
    exit 1
fi
if [[ -n "$combined_model" ]]; then
    model="$combined_model"
    model_given=true
else
    model="$model_option"
fi
if [[ -n "$review_combined_model" && -n "$review_model" ]]; then
    echo "Error: combined review-harness model '$review_combined_model'" >&2
    echo "conflicts with --review-model '$review_model'. Drop one of the two" >&2
    echo "model values." >&2
    exit 1
fi
[[ -n "$review_combined_model" ]] && review_model="$review_combined_model"

if [[ -n "$maintainer_combined_model" && -n "$maintainer_model" ]]; then
    echo "Error: combined maintainer-harness model '$maintainer_combined_model'" >&2
    echo "conflicts with --maintainer-model '$maintainer_model'. Drop one of" >&2
    echo "the two model values." >&2
    exit 1
fi
[[ -n "$maintainer_combined_model" ]] && maintainer_model="$maintainer_combined_model"

if [[ "$model_unchecked" == true && "$model_given" != true ]]; then
    echo "Error: --model-unchecked requires a model, since it sends that" >&2
    echo "value verbatim, from either --model or the combined harness/model" >&2
    echo "form." >&2
    exit 1
fi

# Resolves the model named by $1 (a variable name — "model" or
# "review_model"), in place, when $2 is true, against harness $3. Shared by
# --model and --review-model: both go through the same alias file and
# codex-cache lookup, so a bad --review-model is refused before the clone
# exactly as a bad --model is. $3 is the harness to resolve against rather
# than always the implement $harness, because --review-harness (when
# given) means review_model's aliases and codex cache belong to a
# different harness than model's do.
resolve_model() {
    local varname="$1" given="$2" resolve_harness="$3"
    local aliases_file="$config_dir/aliases.conf"
    local resolved="" source="" cache_file="" cache_label="" cache_rows="" current
    local -a candidates=() known=()

    [[ "$given" == true ]] || return 0
    current="${!varname}"
    if [[ "$model_unchecked" == true ]]; then
        echo "Warning: sending model '$current' verbatim; alias resolution and" >&2
        echo "validation were skipped by --model-unchecked." >&2
        return 0
    fi

    if [[ -f "$aliases_file" ]]; then
        resolved="$(awk -v harness="$resolve_harness" -v alias="$current" '
            /^[[:space:]]*($|#)/ { next }
            $1 == harness && $2 == alias { print $3; exit }
        ' "$aliases_file")"
        if [[ -n "$resolved" ]]; then
            source="$(display_config_path "$aliases_file")"
            if [[ "$resolved" != "$current" ]]; then
                echo "fork-sandbox: model '$current' -> '$resolved' ($source)" >&2
            fi
            printf -v "$varname" '%s' "$resolved"
            return 0
        fi
    fi

    case "$resolve_harness" in
        claude|pi)
            return 0
            ;;
        agy)
            # A tier token (hydrogen, neon, carbon) becomes its agy slug; any
            # other value goes through verbatim and agy itself refuses an
            # unknown slug. One table: FS_AGY_MODEL_SLUGS in the lib.
            resolved="$(fs_agy_model_slug "$current")"
            if [[ "$resolved" != "$current" ]]; then
                echo "fork-sandbox: model '$current' -> '$resolved' (agy tiers)" >&2
            fi
            printf -v "$varname" '%s' "$resolved"
            return 0
            ;;
        codex)
            cache_file="${CODEX_HOME:-$HOME/.codex}/models_cache.json"
            cache_label="$(display_config_path "$cache_file")"
            # No readable cache means there is nothing to validate against,
            # so the value goes through unresolved. Say so: this is the same
            # outcome --model-unchecked asks for, and that flag announces
            # itself. Staying quiet here would let a typo survive the one
            # check meant to catch it before anything is cloned.
            if ! cache_rows="$(jq -er '
                .models | arrays | .[] |
                select(.slug | type == "string") |
                [.slug, (.visibility // "")] | @tsv
            ' "$cache_file" 2>/dev/null)"; then
                echo "Warning: no readable model cache at $cache_label, so" >&2
                echo "'$current' could not be checked and is being sent" >&2
                echo "verbatim. Run codex once to populate the cache." >&2
                return 0
            fi
            mapfile -t known <<< "$cache_rows"

            mapfile -t candidates < <(printf '%s\n' "${known[@]}" |
                awk -F '\t' -v name="$current" '$1 == name { print $1 }')
            if (( ${#candidates[@]} == 0 )); then
                mapfile -t candidates < <(printf '%s\n' "${known[@]}" |
                    awk -F '\t' -v suffix="-$current" '
                        $2 == "list" && substr($1, length($1) - length(suffix) + 1) == suffix { print $1 }
                    ')
            fi
            if (( ${#candidates[@]} == 0 )); then
                mapfile -t candidates < <(printf '%s\n' "${known[@]}" |
                    awk -F '\t' -v name="$current" '
                        $2 == "list" && index($1, name) { print $1 }
                    ')
            fi
            if (( ${#candidates[@]} == 1 )); then
                resolved="${candidates[0]}"
                if [[ "$resolved" != "$current" ]]; then
                    echo "fork-sandbox: model '$current' -> '$resolved' ($cache_label)" >&2
                fi
                printf -v "$varname" '%s' "$resolved"
                return 0
            fi
            if (( ${#candidates[@]} > 1 )); then
                echo "Error: model '$current' is ambiguous for harness codex" >&2
                echo "($cache_label). Matches:" >&2
                printf '  %s\n' "${candidates[@]}" >&2
                echo "Pin it in $(display_config_path "$aliases_file") with a line" >&2
                echo "naming one of the matches, e.g.:" >&2
                echo "  $resolve_harness $current ${candidates[0]}" >&2
                return 1
            fi

            echo "Error: no model matching '$current' for harness codex." >&2
            echo "Known models ($cache_label):" >&2
            printf '%s\n' "${known[@]}" | awk -F '\t' '$2 == "list" { printf "  %s\n", $1 }' >&2
            echo "Pass --model-unchecked to send it anyway." >&2
            return 1
            ;;
    esac
}

# The run's account profile (docs/account-profiles.md), resolved once, here,
# before any model is resolved: a codex seat's model check reads the codex
# home's model cache, and that home is the profile's. Which legs this run
# has decides whether a profile is needed at all -- a Claude login for a
# claude leg, a codex login for a codex leg, a Gemini key for an agy leg
# (not on --k8s, which refuses agy seats outright) -- over every seat that can
# run: a composed pipeline's steps and fix seats, or the legacy shape's
# implement (unless phantom, see impl_seat_is_phantom below), review,
# maintainer and fix seats. With no profiles.env this sets
# FS_PROFILE_VIA=none and every chain below runs exactly as before.
profile_needs_claude=false
profile_needs_codex=false
profile_needs_agy=false
profile_seats=()
if [[ "$preset_is_legacy_shaped" != true ]]; then
    for ((profile_k = 1; profile_k <= preset_step_count; profile_k++)); do
        profile_seats+=("${preset_agent_harness[${preset_step_agent[$profile_k]}]}")
        profile_seats+=("${preset_step_fix_harness[$profile_k]:-}")
    done
else
    [[ "$preset_read_only" == true && "$preset_ro_review" != true ]] \
        || profile_seats+=("$harness")
    profile_seats+=("$review_harness" "$maintainer_harness" "$fix_harness" "$mntfix_harness")
fi
for profile_seat in "${profile_seats[@]}"; do
    [[ "$profile_seat" == claude ]] && profile_needs_claude=true
    [[ "$profile_seat" == codex ]] && profile_needs_codex=true
    [[ "$profile_seat" == agy && "$k8s_mode" != true ]] && profile_needs_agy=true
done
fs_resolve_account_profile "$config_dir" "$script_dir" "$claude_credentials" \
    "$profile_needs_claude" "$profile_needs_codex" \
    "$($no_repo || printf '%s' "$project_path")" "$profile_needs_agy" || exit 1
account_profile="$FS_PROFILE"
account_profile_via="$FS_PROFILE_VIA"
if [[ -n "$FS_PROFILE_CODEX_HOME" ]]; then
    export CODEX_HOME="$FS_PROFILE_CODEX_HOME"
fi
# The agy key file every agy leg's proxy reads: the profile's when one was
# resolved for an agy leg, else empty and the machine-wide agy.env (see the
# agy arm of fs_resolve_harness).
account_agy_env="$FS_PROFILE_AGY_ENV"
# fork-sandbox-k8s.sh's internal handoff, like FORK_SANDBOX_CLAUDE_CREDENTIALS_VIA:
# a --k8s run forwards the chosen credential as --claude-credentials, and
# these keep the profile (and how it was chosen) from being re-resolved or
# flattened to "flag" on the other side.
export FORK_SANDBOX_ACCOUNT_PROFILE="$account_profile"
export FORK_SANDBOX_ACCOUNT_PROFILE_VIA="$account_profile_via"
unset profile_seats profile_seat profile_k

resolve_model model "$model_given" "$harness" || exit 1

review_model_given=false
[[ -n "$review_model" ]] && review_model_given=true
# Against the review harness when one was given -- its aliases and codex
# cache are its own, not the implement harness's -- and against the
# implement harness otherwise, exactly as before --review-harness existed.
resolve_model review_model "$review_model_given" "${review_harness:-$harness}" || exit 1

# The maintainer model resolves against the maintainer harness when one was
# given -- its aliases and codex cache are its own -- and against the
# implement harness otherwise, exactly as the review model does.
maintainer_model_given=false
[[ -n "$maintainer_model" ]] && maintainer_model_given=true
resolve_model maintainer_model "$maintainer_model_given" "${maintainer_harness:-$harness}" || exit 1

# The preset fix seats' models, through the same resolution as every other
# seat's, against their own harness.
fix_model_given=false
[[ -n "$fix_model" ]] && fix_model_given=true
resolve_model fix_model "$fix_model_given" "${fix_harness:-$harness}" || exit 1
mntfix_model_given=false
[[ -n "$mntfix_model" ]] && mntfix_model_given=true
resolve_model mntfix_model "$mntfix_model_given" "${mntfix_harness:-$harness}" || exit 1

# A composed pipeline's step 1, for --dry-run's harness=/model= lines,
# which print before the seat-resolution loop below runs. Kept apart from
# $harness/$model: the composed --harness/--model refusal reads those.
composed_step1_harness=""
composed_step1_model=""
if [[ "$preset_is_legacy_shaped" != true ]]; then
    composed_step1_harness="${preset_agent_harness[${preset_step_agent[1]}]}"
    composed_step1_model="${preset_agent_model[${preset_step_agent[1]}]}"
    composed_step1_model_given=false
    [[ -n "$composed_step1_model" ]] && composed_step1_model_given=true
    # Resolve against the raw "pi-local" spelling, as the seat loop does, so
    # an aliases.conf row keyed on it matches both; fold to "pi" only after.
    resolve_model composed_step1_model "$composed_step1_model_given" \
        "$composed_step1_harness" || exit 1
    [[ "$composed_step1_harness" == "pi-local" ]] && composed_step1_harness="pi"
fi

if [[ "$harness" == "pi" && "$network" != "sealed" && -z "$model" ]]; then
    # A sealed pi run (--network sealed) is model-less by construction --
    # its own arm above sets the model flag only if given one, and
    # agent-sandboxed can discover it -- so this check applies only to a
    # pinned pi run. Within that, a --k8s run is the one allowed
    # model-less case: on a K8S_PROXY_ENDPOINTS install the pod discovers
    # its model, and
    # fork-sandbox-k8s.sh's own install-mode-aware validation is the one
    # authority on whether an endpoint can be resolved at all -- the
    # --endpoint flag, a preset's code-seat key, K8S_DEFAULT_ENDPOINT in
    # k8s.env, or the single registered endpoint -- and it refuses a
    # model-less run on a legacy install with its own message, so this
    # launcher does not pre-empt either. It does not read k8s.env: the
    # endpoint is resolved where the registry lives, and the cluster
    # configuration stays in one place. claude keeps its unconditional
    # requirement below, at both layers.
    if [[ "$k8s_mode" != true ]]; then
        echo "Error: --harness pi needs --model. There is no default: the model" >&2
        echo "is an OpenRouter id, such as moonshotai/kimi-k3. A --k8s run on" >&2
        echo "an endpoints install may instead omit it: name the install's" >&2
        echo "entry with --endpoint or K8S_DEFAULT_ENDPOINT in k8s.env, and" >&2
        echo "the pod discovers its model." >&2
        exit 1
    fi
fi
if [[ "$review_harness_given" == true && "$review_harness" == "pi" \
    && "${review_network:-}" != "sealed" && -z "$review_model" ]]; then
    echo "Error: --review-harness pi needs a model, either in the combined" >&2
    echo "harness/model form (--review-harness pi/moonshotai/kimi-k3) or via" >&2
    echo "--review-model. There is no default." >&2
    exit 1
fi

# Validated here, above both the --k8s dispatch below and the local dry-run
# exit further down, since --outbox-max applies to both paths and must fail
# before either one creates anything. fs_parse_size_bytes already prints its
# own error naming what was given, so there is nothing to add on failure.
outbox_max_bytes="$FS_OUTBOX_MAX_BYTES"
if [[ -n "$outbox_max_arg" ]]; then
    outbox_max_bytes="$(fs_parse_size_bytes "$outbox_max_arg")" || exit 1
fi

# --network sealed means "no network at all", which today only pi against
# a self-hosted endpoint (agent-sandboxed) can deliver -- see
# fs_resolve_harness's pi-local arm, below, which refuses a missing
# model.env for exactly this combination. claude and codex have no
# sandboxed path that talks to a self-hosted endpoint instead of their
# vendor; a local vendor-proxy for them is tabled work, not built, so
# sealed is refused here rather than silently falling back to pinned.
if [[ "$harness" == "claude" && "$network" == "sealed" ]]; then
    echo "Error: --network sealed is not supported with --harness claude." >&2
    echo "A local proxy that lets claude talk to a self-hosted endpoint is" >&2
    echo "tabled, not built -- sealed currently means pi against a" >&2
    echo "self-hosted endpoint only." >&2
    exit 1
fi
# agy is the exception among the vendor harnesses: with --network sealed its
# sandbox reaches the per-run key proxy through a bridge and nothing else,
# the strongest posture it has (see the agy arm of fs_resolve_harness).
if [[ "$harness" == "codex" && "$network" == "sealed" ]]; then
    echo "Error: --network sealed is not supported with --harness codex," >&2
    echo "for the same reason as claude: no self-hosted-endpoint path" >&2
    echo "exists for it yet." >&2
    exit 1
fi

# The same rule, one seat at a time, for the three other legs a preset's
# per-seat network: key (or the pi-local aliases above, which already
# normalize their seat's harness to "pi" before this runs) can seal on its
# own -- there is no --review-network or --maintainer-network flag, so a
# preset is the only route to a "claude"/"codex" seat claiming sealed, and
# without this check it was accepted silently (see §2 in the review that
# found it).
if [[ "$review_harness_given" == true && "${review_network:-}" == "sealed" \
    && "$review_harness" != "pi" && "$review_harness" != "agy" ]]; then
    echo "Error: network 'sealed' is not supported on the review seat with" >&2
    echo "--review-harness $review_harness. Sealed means a self-hosted" >&2
    echo "endpoint, and no such path exists for $review_harness yet --" >&2
    echo "only pi has one." >&2
    exit 1
fi
if [[ -n "$fix_harness" && "${fix_network:-}" == "sealed" \
    && "$fix_harness" != "pi" && "$fix_harness" != "agy" ]]; then
    echo "Error: network 'sealed' is not supported on the review fix seat" >&2
    echo "with harness $fix_harness. Sealed means a self-hosted endpoint," >&2
    echo "and no such path exists for $fix_harness yet -- only pi has one." >&2
    exit 1
fi
if [[ -n "$mntfix_harness" && "${mntfix_network:-}" == "sealed" \
    && "$mntfix_harness" != "pi" && "$mntfix_harness" != "agy" ]]; then
    echo "Error: network 'sealed' is not supported on the maintain fix seat" >&2
    echo "with harness $mntfix_harness. Sealed means a self-hosted endpoint," >&2
    echo "and no such path exists for $mntfix_harness yet -- only pi has" >&2
    echo "one." >&2
    exit 1
fi
if [[ "$maintainer_harness_given" == true \
    && "${maintainer_network:-}" == "sealed" \
    && "$maintainer_harness" != "pi" && "$maintainer_harness" != "agy" ]]; then
    echo "Error: network 'sealed' is not supported on the maintainer seat" >&2
    echo "with --maintainer-harness $maintainer_harness. Sealed means a" >&2
    echo "self-hosted endpoint, and no such path exists for" >&2
    echo "$maintainer_harness yet -- only pi has one." >&2
    exit 1
fi

# --model-endpoint: one URL in place of model.env's MODEL_ENDPOINT, for a
# run whose every seat is sealed pi. Checked here, ahead of the --k8s
# dispatch and the dry-run exit, so a misplaced value is refused before
# anything is created. http:// only: agent-sandboxed refuses an https
# endpoint (its sealed bridge cannot carry one), and catching that here
# saves a clone. A non-empty host; no whitespace, since the value is one
# argv word all the way to agent-sandboxed.
#
# Every seat, not some: a run that mixes a sealed pi seat with any other
# would leave which legs the URL applies to a guess, and the endpoint is
# recorded as the run's own, so a guess would mislabel the run. A seat that
# never runs a leg (the phantom implement seat of a maintain-only
# read-only pipeline, or of a composed pipeline) is not counted.
model_endpoint=""
all_seats_sealed_pi=false
# Prints the first seat of this run that is NOT sealed pi, as
# "<seat> (<harness>, network <network>)", or nothing when all are.
fs_first_unsealed_seat() {
    local -a seats=()
    local k agent
    if [[ "$preset_is_legacy_shaped" == true ]]; then
        if [[ ! ( "$preset_read_only" == true && "$preset_ro_review" != true ) ]]; then
            seats+=("code seat|$harness|$network")
        fi
        [[ -n "$review_harness" ]] && seats+=("review seat|$review_harness|${review_network:-}")
        [[ -n "$fix_harness" ]] && seats+=("review fix seat|$fix_harness|${fix_network:-}")
        [[ -n "$mntfix_harness" ]] && seats+=("maintain fix seat|$mntfix_harness|${mntfix_network:-}")
        [[ -n "$maintainer_harness" ]] && seats+=("maintainer seat|$maintainer_harness|${maintainer_network:-}")
    else
        for ((k = 1; k <= preset_step_count; k++)); do
            agent="${preset_step_agent[$k]}"
            seats+=("step $k|${preset_agent_harness[$agent]}|${preset_agent_network[$agent]:-}")
            if [[ -n "${preset_step_fix_harness[$k]:-}" ]]; then
                seats+=("step $k fix seat|${preset_step_fix_harness[$k]}|${preset_step_fix_network[$k]:-}")
            fi
        done
    fi
    local seat name h n
    for seat in "${seats[@]}"; do
        IFS='|' read -r name h n <<< "$seat"
        [[ "$h" == "pi-local" ]] && { h=pi; n=sealed; }
        if [[ "$h" != pi || "$n" != sealed ]]; then
            printf '%s (%s, network %s)' "$name" "$h" "${n:-pinned}"
            return 0
        fi
    done
}
model_endpoint_unsealed="$(fs_first_unsealed_seat)"
[[ "$k8s_mode" != true && -z "$model_endpoint_unsealed" ]] && all_seats_sealed_pi=true
if [[ -n "$model_endpoint_arg" ]]; then
    if [[ "$k8s_mode" == true ]]; then
        echo "Error: --model-endpoint applies to a local sealed pi run only, not --k8s (which names its endpoint with --endpoint)." >&2
        exit 1
    fi
    if [[ -n "$model_endpoint_unsealed" ]]; then
        echo "Error: --model-endpoint needs every seat to be pi with --network sealed, but the $model_endpoint_unsealed is not." >&2
        exit 1
    fi
    model_endpoint_re='^http://[^/?#:[:space:]][^/?#[:space:]]*([/?#][^[:space:]]*)?$'
    if [[ ! "$model_endpoint_arg" =~ $model_endpoint_re ]]; then
        echo "Error: --model-endpoint takes an absolute http:// URL with a host (a sealed run's bridge cannot carry https), not '$model_endpoint_arg'." >&2
        exit 1
    fi
    fs_reject_unsafe_chars "$model_endpoint_arg" || exit 1
    model_endpoint="$model_endpoint_arg"
fi

# The agent kit: machine-level extra skills, bound like the review kit (see
# review_kit_flags below). The list is AGENT_KIT_SKILLS in kit.env, then every
# --kit-skill in the order given. Repeats are dropped, first one wins, and so
# are the review kit's own two skills, which are bound anyway. Resolved here,
# above the --k8s dispatch, so a bad name fails before anything is created and
# the cluster refusal sits ahead of the exec.
agent_kit_names=()
agent_kit_sources=()
agent_kit_dirs=()
agent_kit_seen=" commit-then-review code-review-portable "
agent_kit_raw="$(fs_read_env_value "$config_dir/kit.env" AGENT_KIT_SKILLS || true)"
agent_kit_raw="${agent_kit_raw#\"}"; agent_kit_raw="${agent_kit_raw%\"}"
agent_kit_raw="${agent_kit_raw#\'}"; agent_kit_raw="${agent_kit_raw%\'}"
agent_kit_raw="${agent_kit_raw//,/ }"
read -r -a agent_kit_machine <<< "$agent_kit_raw"
for agent_kit_name in "${agent_kit_machine[@]}"; do
    [[ "$agent_kit_seen" == *" $agent_kit_name "* ]] && continue
    agent_kit_seen+="$agent_kit_name "
    agent_kit_names+=("$agent_kit_name")
    agent_kit_sources+=("kit.env")
done
for agent_kit_name in "${kit_skill_flags[@]}"; do
    [[ "$agent_kit_seen" == *" $agent_kit_name "* ]] && continue
    agent_kit_seen+="$agent_kit_name "
    agent_kit_names+=("$agent_kit_name")
    agent_kit_sources+=("--kit-skill")
done
if [[ "$k8s_mode" == true ]]; then
    if (( ${#kit_skill_flags[@]} )); then
        echo "Error: --kit-skill is not supported with --k8s. The cluster path does not ship extra skills." >&2
        exit 1
    fi
    if (( ${#agent_kit_names[@]} )); then
        echo "NOTICE: this --k8s run will not have the agent kit skills named in kit.env: ${agent_kit_names[*]}. The cluster path does not ship extra skills." >&2
    fi
else
    for agent_kit_i in "${!agent_kit_names[@]}"; do
        agent_kit_name="${agent_kit_names[$agent_kit_i]}"
        agent_kit_src="${agent_kit_sources[$agent_kit_i]}"
        if [[ ! "$agent_kit_name" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
            echo "Error: agent kit skill '$agent_kit_name' (from $agent_kit_src) is not a valid skill name." >&2
            echo "A name starts with a letter or digit and holds only letters, digits, '.', '_' and '-'." >&2
            exit 1
        fi
        agent_kit_dir="$HOME/.claude/skills/$agent_kit_name"
        if [[ ! -d "$agent_kit_dir" ]]; then
            echo "Error: agent kit skill '$agent_kit_name' (from $agent_kit_src) has no directory at $agent_kit_dir." >&2
            exit 1
        fi
        if [[ ! -f "$agent_kit_dir/SKILL.md" ]]; then
            echo "Error: agent kit skill '$agent_kit_name' (from $agent_kit_src) has no SKILL.md in $agent_kit_dir." >&2
            exit 1
        fi
        fs_reject_unsafe_chars "$agent_kit_dir" || exit 1
        agent_kit_dirs+=("$agent_kit_dir")
    done
fi
unset agent_kit_raw agent_kit_machine agent_kit_name agent_kit_src agent_kit_dir agent_kit_i agent_kit_seen agent_kit_sources

# --review-loop/--review-model/--review-harness/--maintainer-* describe
# the fixed one-code/one-review/one-maintain skeleton and only make
# sense against a preset shaped like it (or no preset at all, which is
# trivially that shape -- preset_is_legacy_shaped defaults true then). A
# composed pipeline has no single review or maintain seat for these to
# override, so refuse outright rather than silently ignoring the flag or
# overriding the wrong step -- before the checks just below, which would
# otherwise fire their own, less specific "requires --review-loop"-style
# message first since review_loop_cap/maintainer_loop_cap never get set for
# a composed pipeline. --model/--harness are narrower: they only become
# ambiguous for every composed pipeline: command-line overrides do not name
# a step. The runner walks the preset's step list directly.
#
# Placed above the --k8s dispatch block below rather than after it: both the
# local path and --k8s must refuse the same combinations the same way, and
# --k8s execs away before ever reaching this script's post-dispatch code, so
# a single copy that runs before the dispatch is the only way for both paths
# to share it.
if [[ -n "$preset_name" && "$preset_is_legacy_shaped" != true ]]; then
    if [[ -n "$review_loop_arg" ]]; then
        echo "Error: --review-loop cannot be combined with preset '$preset_name':" >&2
        echo "composed pipeline; edit the preset or pick another." >&2
        exit 1
    fi
    if [[ -n "$review_model" ]]; then
        echo "Error: --review-model cannot be combined with preset '$preset_name':" >&2
        echo "composed pipeline; edit the preset or pick another." >&2
        exit 1
    fi
    if [[ "$review_harness_given" == true ]]; then
        echo "Error: --review-harness cannot be combined with preset '$preset_name':" >&2
        echo "composed pipeline; edit the preset or pick another." >&2
        exit 1
    fi
    if [[ -n "$maintainer_loop_arg" ]]; then
        echo "Error: --maintainer-loop cannot be combined with preset '$preset_name':" >&2
        echo "composed pipeline; edit the preset or pick another." >&2
        exit 1
    fi
    if [[ -n "$maintainer_model" ]]; then
        echo "Error: --maintainer-model cannot be combined with preset '$preset_name':" >&2
        echo "composed pipeline; edit the preset or pick another." >&2
        exit 1
    fi
    if [[ "$maintainer_harness_given" == true ]]; then
        echo "Error: --maintainer-harness cannot be combined with preset '$preset_name':" >&2
        echo "composed pipeline; edit the preset or pick another." >&2
        exit 1
    fi
    if [[ "$model_given" == true ]]; then
        echo "Error: --model cannot be combined with preset '$preset_name':" >&2
        echo "composed pipeline; edit the preset or pick another." >&2
        exit 1
    fi
    if [[ "$harness_given" == true ]]; then
        echo "Error: --harness cannot be combined with preset '$preset_name':" >&2
        echo "composed pipeline; edit the preset or pick another." >&2
        exit 1
    fi
    # A composed pipeline has no single seat for a command-line
    # --claude-args/--pi-args/--codex-args to land on either -- each agent
    # already carries its own claude-args/pi-args/codex-args key, which now
    # reaches every leg that agent sits (see the composed seat-resolution
    # loop and fs_build_sandbox_cmd below), so the route is the preset, not
    # the flag. Refuse outright, the same shape as the flags just above,
    # rather than silently applying a flag's value to every seat of its
    # harness or picking one seat to override.
    if [[ -n "$claude_extra_args" ]]; then
        echo "Error: --claude-args cannot be combined with preset '$preset_name':" >&2
        echo "composed pipeline; give the agent its own claude-args key instead." >&2
        exit 1
    fi
    # --effort is not refused here: it was compiled onto every coding
    # seat's own arguments right after the parse.
    if [[ -n "$pi_extra_args" ]]; then
        echo "Error: --pi-args cannot be combined with preset '$preset_name':" >&2
        echo "composed pipeline; give the agent its own pi-args key instead." >&2
        exit 1
    fi
    if [[ -n "$codex_extra_args" ]]; then
        echo "Error: --codex-args cannot be combined with preset '$preset_name':" >&2
        echo "composed pipeline; give the agent its own codex-args key instead." >&2
        exit 1
    fi
    # The transcript store wires into the pipeline's own first code step's
    # seat -- that step's "s<K>resume_sandbox_cmd" (pass 1) and
    # "s<K>cont_sandbox_cmd" (its --refresh-at continuations), built below
    # the same way impl_sandbox_cmd/cont_sandbox_cmd are for a legacy-shaped
    # run -- never into any other step's seat, so this is never the seat's model and
    # arguments going missing, the way patching a bare --model/--harness
    # into the wrong seat would be. Only a claude seat can hold a store
    # today (claude-sandboxed's own --session-state bind, and this pod
    # leg's own claude invocation, below): refuse a pipeline with no code
    # step at all, or whose first code step sits a different harness,
    # naming which seat and why, rather than silently running without
    # continuity.
    if [[ -n "$session_state" ]]; then
        if [[ -z "$preset_session_step_idx" ]]; then
            echo "Error: --session-state cannot be combined with preset '$preset_name':" >&2
            echo "this pipeline has no code step, so there is no coding leg for a" >&2
            echo "transcript store to attach to." >&2
            exit 1
        fi
        # The runner wires the store only into a code leg that runs as step
        # 1 (fs_impl_leg_ran_at_step1); a later code step runs through
        # run_leg and fs_refresh_chain, which never carry it.
        if [[ "$preset_session_step_idx" != 1 ]]; then
            echo "Error: --session-state cannot be combined with preset '$preset_name':" >&2
            echo "its first code step is step $preset_session_step_idx, not step 1. A" >&2
            echo "transcript store attaches only to a code step that opens the pipeline." >&2
            exit 1
        fi
        preset_session_step_harness="${preset_agent_harness[$preset_session_step_agent]}"
        if [[ "$preset_session_step_harness" != claude ]]; then
            echo "Error: --session-state cannot be combined with preset '$preset_name':" >&2
            echo "step $preset_session_step_idx (agent '$preset_session_step_agent') is the" >&2
            echo "pipeline's first code step, and its seat's harness is" >&2
            echo "'$preset_session_step_harness' -- a transcript store wires into a claude" >&2
            echo "seat only." >&2
            exit 1
        fi
    fi
fi

# --review-brief is checked here, after the pipeline is compiled (a legacy-
# shaped preset's loops are in review_loop_arg/maintainer_loop_arg by now)
# and before --k8s execs away, so both paths refuse the same launches.
# run_has_review_step: the run has a review or maintain leg for a caller's
# per-run review inputs to land on.
run_has_review_step=false
if [[ -n "$review_loop_arg" || -n "$maintainer_loop_arg" || "$review_only" == true ]]; then
    run_has_review_step=true
elif [[ -n "$preset_name" && "$preset_is_legacy_shaped" != true ]]; then
    for ((rhr_k = 1; rhr_k <= preset_step_count; rhr_k++)); do
        case "${preset_step_action[$rhr_k]}" in
            review|maintain) run_has_review_step=true ;;
        esac
    done
    unset rhr_k
fi
if [[ -n "$review_brief_file" ]]; then
    if [[ "$run_has_review_step" != true ]]; then
        echo "Error: --review-brief needs a run with a review or maintain step;" >&2
        echo "this run has none for the brief to reach." >&2
        exit 1
    fi
    if [[ "$k8s_mode" == true && -z "$preset_name" ]]; then
        echo "Error: --review-brief on --k8s needs a --pipeline or --preset run:" >&2
        echo "only the composed cluster path renders its prompts on this host." >&2
        exit 1
    fi
    fs_check_caller_input_file --review-brief "$review_brief_file" || exit 1
fi
# --finalize-script rewrites the history a code step made, after the last
# leg: a run with no code step, or a read-only one, has nothing to fold.
if [[ -n "$finalize_floor" && -z "$finalize_script_file" ]]; then
    echo "Error: --finalize-floor only applies with --finalize-script." >&2
    exit 1
fi
if [[ -n "$finalize_script_file" ]]; then
    run_has_code_step=false
    if [[ -n "$preset_name" && "$review_only" != true && "$preset_read_only" != true \
        && "$preset_ro_multi" != true ]]; then
        for ((rhc_k = 1; rhc_k <= preset_step_count; rhc_k++)); do
            [[ "${preset_step_action[$rhc_k]}" == code ]] && run_has_code_step=true
        done
        unset rhc_k
    fi
    if [[ "$run_has_code_step" != true ]]; then
        echo "Error: --finalize-script needs a --pipeline or --preset run with a" >&2
        echo "code step, not a read-only one: there is no history of its own" >&2
        echo "for it to finalize." >&2
        exit 1
    fi
    fs_check_caller_input_file --finalize-script "$finalize_script_file" || exit 1
    if [[ -n "$finalize_floor" && ! "$finalize_floor" =~ ^[0-9a-f]{40}([0-9a-f]{24})?$ ]]; then
        echo "Error: --finalize-floor takes a full lowercase commit sha (40 or 64" >&2
        echo "hex digits), not '$finalize_floor'." >&2
        exit 1
    fi
fi
# --cover-only rewrites a held wake's reply on a reviewed branch: one code
# leg, a finalize step after it, and nothing that would review or reshape.
if [[ -n "$cover_only_base" ]]; then
    if [[ ! "$cover_only_base" =~ ^[0-9a-f]{40}([0-9a-f]{24})?$ ]]; then
        echo "Error: --cover-only takes a full lowercase commit sha (40 or 64" >&2
        echo "hex digits), not '$cover_only_base'." >&2
        exit 1
    fi
    if [[ -z "$checkout_ref" || -z "$finalize_script_file" ]]; then
        echo "Error: --cover-only needs --checkout (the reviewed head) and" >&2
        echo "--finalize-script: it reruns finalize on a branch it does not change." >&2
        exit 1
    fi
    if [[ "$review_only" == true || "$wake_reply" == true || -n "$review_brief_file" \
        || "$preset_step_count" != 1 || "${preset_step_action[1]:-}" != code ]]; then
        echo "Error: --cover-only needs a --pipeline of exactly one code step, and" >&2
        echo "no --review-only, --wake-reply or --review-brief: its one leg" >&2
        echo "rewrites the reply and changes nothing else." >&2
        exit 1
    fi
fi
# --wake-reply marks a postmaster wake of a composed seat, whose code leg
# is never the last word: a run with no later leg has no one to tell.
if [[ "$wake_reply" == true ]]; then
    if [[ "$run_has_review_step" != true ]]; then
        echo "Error: --wake-reply needs a run with a review or maintain step;" >&2
        echo "a single-leg run's code leg already owns its reply." >&2
        exit 1
    fi
    if [[ "$k8s_mode" == true && -z "$preset_name" ]]; then
        echo "Error: --wake-reply on --k8s needs a --pipeline or --preset run:" >&2
        echo "only the composed cluster path renders its prompts on this host." >&2
        exit 1
    fi
fi

# --k8s dispatches the whole run to fork-sandbox-k8s.sh run, which submits it
# as a Kubernetes Job -- see the header comment above and
# docs/kubernetes-runs.md. This block is placed here, before the review-loop,
# prompt-overlay and local dry-run handling below, on purpose: every one of
# those belongs to the LOCAL sandbox path, and --k8s must refuse (or ignore
# outright) every flag among them rather than let this script's own
# machinery run and then throw its result away. The harness and model are
# already resolved above, exactly as a local run resolves them, so this
# reuses that work rather than re-implementing it.
if [[ "$k8s_mode" == true ]]; then
    # Check this before the legacy codex-on-k8s refusal: the flag has no
    # k8s path regardless of harness, and must not disappear behind it.
    if [[ -n "$codex_extra_args" ]]; then
        echo "Error: --codex-args is not supported with --k8s. It passes flags" >&2
        echo "to codex exec, and the cluster invocation has no route for" >&2
        echo "this command-line flag. Use a composed agent's codex-args key." >&2
        exit 1
    fi
    # A composed (non-legacy-shaped) pipeline runs through the one shared
    # runner in a pod, the same run.sh body a local run executes --
    # k8s_runner_mode marks that path from here on, so every stage below
    # that still assumes the legacy fixed skeleton (the harness/network/
    # model checks against the TOP-LEVEL $harness/$model/$network, which
    # are the phantom legacy seat's values here, never a real step's --
    # the coherence block above already refuses --harness/--model against
    # any composed preset, so these would misfire against defaults that
    # name nothing) can tell the two apart. In place of one blanket
    # refusal, each composed seat (every step, and every step's fix seat
    # where one applies) is checked against exactly what the pod cannot
    # honor: a sealed/pi-local network (the cluster enforces
    # isolation with NetworkPolicy instead, a separate axis this key does
    # not cover), and a claude or pi seat with no model (the pod's
    # entrypoint has no per-seat model discovery for a composed run yet).
    k8s_runner_mode=false
    composed_has_claude_seat=false
    if [[ -n "$preset_name" && "$preset_is_legacy_shaped" != true ]]; then
        k8s_runner_mode=true
        for ((k8s_seat_k = 1; k8s_seat_k <= preset_step_count; k8s_seat_k++)); do
            k8s_seat_agent="${preset_step_agent[$k8s_seat_k]}"
            k8s_seat_harness="${preset_agent_harness[$k8s_seat_agent]}"
            k8s_seat_model="${preset_agent_model[$k8s_seat_agent]}"
            k8s_seat_network="${preset_agent_network[$k8s_seat_agent]}"
            [[ "$k8s_seat_harness" == "claude" ]] && composed_has_claude_seat=true
            if [[ "$k8s_seat_network" == "sealed" || "$k8s_seat_harness" == "pi-local" ]]; then
                echo "Error: --k8s cannot run step $k8s_seat_k (agent '$k8s_seat_agent'): a" >&2
                echo "cluster pod still reaches the in-cluster model proxy, so a sealed" >&2
                echo "(pi-local) seat would be a false claim there -- cluster isolation" >&2
                echo "is enforced by NetworkPolicy instead, a separate axis this seat's" >&2
                echo "network key does not cover." >&2
                exit 1
            fi
            if [[ "$k8s_seat_harness" == "claude" && -z "$k8s_seat_model" ]]; then
                echo "Error: --k8s cannot run step $k8s_seat_k (agent '$k8s_seat_agent'): it is a" >&2
                echo "claude seat with no model -- the pod's entrypoint has no default to" >&2
                echo "fall back to, unlike a local claude run." >&2
                exit 1
            fi
            if [[ ( "$k8s_seat_harness" == "pi" || "$k8s_seat_harness" == "pi-local" ) \
                && -z "$k8s_seat_model" ]]; then
                echo "Error: --k8s cannot run step $k8s_seat_k (agent '$k8s_seat_agent'): it is a" >&2
                echo "pi seat with no model -- a composed --k8s run has no per-seat model" >&2
                echo "discovery yet (unlike the legacy --endpoint shape), so every pi" >&2
                echo "seat needs an explicit model." >&2
                exit 1
            fi
            if [[ "${preset_step_action[$k8s_seat_k]}" != code \
                && "${preset_step_action[$k8s_seat_k]}" != plan \
                && "$preset_ro_multi" != true ]]; then
                k8s_seat_fix_harness="${preset_step_fix_harness[$k8s_seat_k]}"
                k8s_seat_fix_model="${preset_step_fix_model[$k8s_seat_k]}"
                k8s_seat_fix_network="${preset_step_fix_network[$k8s_seat_k]}"
                [[ "$k8s_seat_fix_harness" == "claude" ]] && composed_has_claude_seat=true
                if [[ "$k8s_seat_fix_network" == "sealed" || "$k8s_seat_fix_harness" == "pi-local" ]]; then
                    echo "Error: --k8s cannot run step $k8s_seat_k's fix seat: a cluster pod" >&2
                    echo "still reaches the in-cluster model proxy, so a sealed (pi-local)" >&2
                    echo "seat would be a false claim there." >&2
                    exit 1
                fi
                if [[ "$k8s_seat_fix_harness" == "claude" && -z "$k8s_seat_fix_model" ]]; then
                    echo "Error: --k8s cannot run step $k8s_seat_k's fix seat: it is a claude" >&2
                    echo "seat with no model." >&2
                    exit 1
                fi
                if [[ ( "$k8s_seat_fix_harness" == "pi" || "$k8s_seat_fix_harness" == "pi-local" ) \
                    && -z "$k8s_seat_fix_model" ]]; then
                    echo "Error: --k8s cannot run step $k8s_seat_k's fix seat: it is a pi seat" >&2
                    echo "with no model." >&2
                    exit 1
                fi
            fi
        done
    fi
    if [[ "$k8s_runner_mode" != true && "$harness" != "pi" && "$harness" != "claude" ]]; then
        # Only a preset's --harness override lands here: a bare
        # --k8s --harness codex was already translated into a one-step
        # composed run above.
        echo "Error: --harness $harness cannot override preset '$preset_name' on" >&2
        echo "--k8s. A codex seat on a cluster runs only in a composed run;" >&2
        echo "seat codex in the preset's own agent instead." >&2
        exit 1
    fi
    # A cluster pod still reaches the in-cluster model proxy regardless of
    # harness, so "sealed" would be a false claim there -- cluster isolation
    # is enforced by NetworkPolicy instead, a separate axis this flag does
    # not cover and that this round does not build a cluster-sealed
    # counterpart for. Unconditional (legacy and composed both): this is
    # the top-level --network flag itself, never a composed seat's own
    # (those are checked above), and a composed preset passing it through
    # unchallenged would be the one way this explicit flag went unchecked.
    if [[ "$network" == "sealed" ]]; then
        if [[ "$harness_alias_pi_local" == true ]]; then
            echo "Error: --harness pi-local is not supported with --k8s. A" >&2
        else
            echo "Error: --network sealed is not supported with --k8s. A" >&2
        fi
        echo "cluster pod still reaches the in-cluster model proxy, so" >&2
        echo "\"sealed\" would be a false claim there -- cluster isolation" >&2
        echo "is enforced by NetworkPolicy instead, a separate axis this" >&2
        echo "flag does not cover." >&2
        exit 1
    fi
    if [[ "$k8s_runner_mode" != true && "$harness" == "claude" && -z "$model" ]]; then
        echo "Error: --k8s --harness claude needs --model. A local claude run" >&2
        echo "can fall back to the claude CLI's own default, but the pod's" >&2
        echo "entrypoint has no such fallback -- pass a Claude Code model" >&2
        echo "name, such as opus or sonnet." >&2
        exit 1
    fi

    # Flags that name local-sandbox machinery a cluster run has no
    # equivalent of AT ALL, and never will: bubblewrap arguments, the claude
    # CLI, per-run docker-compose services, and the detached tmux session this
    # script normally launches.
    if [[ -n "$sandbox_args" ]]; then
        echo "Error: --sandbox-args is not supported with --k8s. It passes flags" >&2
        echo "to claude-sandboxed, the bubblewrap wrapper -- a Kubernetes pod has" >&2
        echo "no bubblewrap to pass them to." >&2
        exit 1
    fi
    if [[ -n "$fixtures_dir" ]]; then
        echo "Error: --fixtures is not supported with --k8s. It binds a host" >&2
        echo "directory into a local sandbox; a cluster run has no host directory" >&2
        echo "to bind." >&2
        exit 1
    fi
    if [[ -n "$claude_extra_args" ]]; then
        echo "Error: --claude-args is not supported with --k8s. It passes flags" >&2
        echo "to the claude CLI, and the pod's own claude invocation (when" >&2
        echo "--harness claude) is fixed -- there is no flag yet to extend it." >&2
        exit 1
    fi
    if [[ -n "$review_extra_args" || -n "$mnt_extra_args" ]]; then
        echo "Error: a review or maintain agent's claude-args, pi-args or codex-args" >&2
        echo "are not supported with --k8s. The pod's reviewer and maintainer" >&2
        echo "invocations are fixed -- there is no flag yet to extend them." >&2
        exit 1
    fi
    if [[ -n "$clone_dir_flag" ]]; then
        echo "Error: --clone-dir is not supported with --k8s. It persists a clone" >&2
        echo "on a host directory between wakes, and a cluster Job's pod" >&2
        echo "filesystem dies with the Job -- there is nothing for a later" >&2
        echo "wake to reuse." >&2
        exit 1
    fi
    if [[ "$keep_session" == true ]]; then
        echo "Error: --keep-session is not supported with --k8s. It holds open" >&2
        echo "the detached tmux session a local run starts on the end of the" >&2
        echo "run; a --k8s run execs fork-sandbox-k8s.sh directly and never" >&2
        echo "creates one. A cluster run already blocks in this shell until it" >&2
        echo "finishes, which is what --foreground asks for locally, so that" >&2
        echo "flag is accepted (and redundant) rather than refused." >&2
        exit 1
    fi

    # Flags that name a real capability this --k8s path does not carry yet
    # -- a later round of work, not a permanent no. Each message says what
    # is missing and, where the capability exists elsewhere, where it is.
    if [[ -n "$prompts_dir_arg" ]]; then
        echo "Error: --prompts-dir is not yet supported with --k8s. The overlay" >&2
        echo "is layered onto a generated per-leg prompt, and the cluster path" >&2
        echo "sends the handoff file straight through with no generated prompt" >&2
        echo "to layer it onto." >&2
        exit 1
    fi
    # Flag coherence comes before harness rules: whether the combination
    # even makes sense at all, regardless of --harness, is checked first,
    # exactly the same wording (and rule) as the general non-k8s path
    # applies at the equivalent point below -- this script's own dry-run
    # approval, above, must not approve something a real --k8s run refuses.
    if [[ -n "$review_model" && -z "$review_loop_arg" ]]; then
        echo "Error: --review-model only applies to review legs and requires" >&2
        echo "--review-loop." >&2
        exit 1
    fi
    # The single-leg cluster path has no maintainer tier: its pod review
    # loop is the only review it carries. A flag-only --harness claude run
    # with --maintainer-loop never reaches this block -- it was translated
    # into a composed pipeline (k8s-harness-claude, near the top), whose
    # shared runner seats the maintain step in the pod. A --harness pi run
    # cannot be translated the same way (a composed pi seat has no
    # --endpoint model discovery), so its maintainer flags stay refused,
    # all three by name at once rather than accepted and dropped.
    if [[ "$harness" == pi ]] \
        && [[ -n "$maintainer_loop_arg" || "$maintainer_harness_given" == true || -n "$maintainer_model" ]]; then
        echo "Error: --maintainer-loop is not supported with --k8s --harness pi," >&2
        echo "nor are its --maintainer-harness and --maintainer-model flags. A" >&2
        echo "cluster pi run has no maintainer tier -- the pod's own review loop" >&2
        echo "is the only review it carries. Use --harness claude, or a" >&2
        echo "--pipeline/--preset whose pi seats name their models." >&2
        exit 1
    fi
    # Still set here on a claude run only when a legacy-shaped preset named
    # no maintain step and the flag added one: the translation skips preset
    # runs, so this would reach the single-leg path and be dropped there.
    if [[ -n "$maintainer_loop_arg" ]]; then
        echo "Error: --maintainer-loop cannot add a maintainer tier to preset" >&2
        echo "'$preset_name' on --k8s. The single-leg cluster path has none; add a" >&2
        echo "maintain step to the preset (or --pipeline) so it runs composed." >&2
        exit 1
    fi
    # --harness claude: a maintainer flag without --maintainer-loop was not
    # translated, and is the same coherence error it is locally.
    if [[ -n "$maintainer_model" && -z "$maintainer_loop_arg" ]]; then
        echo "Error: --maintainer-model only applies to maintainer legs and requires" >&2
        echo "--maintainer-loop." >&2
        exit 1
    fi
    if [[ "$maintainer_harness_given" == true && -z "$maintainer_loop_arg" ]]; then
        echo "Error: --maintainer-harness only applies to maintainer legs and requires" >&2
        echo "--maintainer-loop." >&2
        exit 1
    fi
    if [[ -n "$fix_harness" || -n "$mntfix_harness" || "$code_repeat" != "1" \
        || "$fix_repeat" != "1" || "$mntfix_repeat" != "1" ]]; then
        echo "Error: preset fix seats and repeat are not yet supported with" >&2
        echo "--k8s. The pod's own review loop runs its fix legs on the" >&2
        echo "coding model, once each; a cluster run wants a preset shaped" >&2
        echo "for the cluster." >&2
        exit 1
    fi
    if [[ "$harness" == "pi" ]]; then
        if [[ "$review_harness_given" == true ]]; then
            echo "Error: --review-harness is not supported with --k8s --harness" >&2
            echo "pi. The pod's review loop always runs pi against the model" >&2
            echo "proxy; use --review-model to give it a different model, not" >&2
            echo "--review-harness." >&2
            exit 1
        fi
    else
        # harness == claude here -- pi-local and codex were already refused
        # above, before this point. A review loop on any harness but pi was
        # translated into a composed pipeline (k8s-harness-claude, near the
        # top) and never reaches this block; what does is the single-leg
        # path's own shape, a claude code leg with a pi review loop, whose
        # model the unconditional --review-harness pi check above already
        # required. That leaves --review-harness without --review-loop, the
        # same coherence error it is locally.
        if [[ "$review_harness_given" == true && -z "$review_loop_arg" ]]; then
            echo "Error: --review-harness only applies to review legs and requires" >&2
            echo "--review-loop." >&2
            exit 1
        fi
        # A non-pi review loop still here came from flags layered on a
        # legacy-shaped preset, which the translation skips. The single-leg
        # pod loop would run pi with a claude model name.
        if [[ -n "$review_loop_arg" && "$review_harness" != pi ]]; then
            echo "Error: --review-loop on top of preset '$preset_name' would review" >&2
            echo "with ${review_harness:-claude} on --k8s, and the single-leg cluster" >&2
            echo "path's review loop runs pi only. Add a review step to the preset" >&2
            echo "(or --pipeline) so it runs composed, or pass --review-harness pi" >&2
            echo "with an OpenRouter --review-model." >&2
            exit 1
        fi
    fi
    # Which Claude credential the pod's claude CLI authenticates as:
    # --claude-credentials, else CLAUDE_CREDENTIALS in claude.env, else a
    # launcher-balanced choice from an operator-configured pool
    # (CLAUDE_CREDENTIAL_POOL + CLAUDE_HEADROOM_HOOK, see
    # fs_balance_claude_credential in fork-sandbox-lib.sh) -- the identical
    # chain the local path below resolves. Resolved HERE, on this side of
    # the exec below, and forwarded into k8s_argv as --claude-credentials
    # so fork-sandbox-k8s.sh's own cmd_submit -- which carries this same
    # precedence chain, duplicated rather than shared for the reason given
    # at fs_balance_claude_credential's own header -- sees an
    # operator-supplied flag and skips its own balance branch entirely.
    # That is not an optimization: a run that resolved here AND let
    # cmd_submit resolve again would invoke the operator's headroom hook
    # twice, possibly landing on two different accounts if health changes
    # between the two calls.
    claude_credentials_resolved="$claude_credentials"
    claude_credentials_via="default"
    # $harness is the phantom legacy seat's value for a composed run (the
    # coherence block above always refuses an explicit --harness against
    # a composed preset, so it never carries a real step's harness) --
    # composed_has_claude_seat, computed over every real step and fix seat
    # above, is the question this branch actually needs answered there.
    #
    # With account profiles configured, the profile resolution above
    # already chose (and existence-checked) the credential; nothing below
    # may pick a second one.
    if [[ "$account_profile_via" != none ]]; then
        claude_credentials_resolved="$FS_PROFILE_CLAUDE_CRED"
        claude_credentials_via="$FS_PROFILE_CLAUDE_VIA"
    elif (( FS_PROFILES_ACTIVE )); then
        # Profiles configured, no seat needing a Claude login: never fall
        # back to the machine-wide balancer (see the local chain below).
        :
    elif [[ -n "$claude_credentials" ]]; then
        claude_credentials_via="flag"
    elif [[ "$k8s_runner_mode" == true && "$composed_has_claude_seat" == true ]] \
        || [[ "$k8s_runner_mode" != true && "$harness" == "claude" ]]; then
        claude_credentials_config="$(fs_read_env_value "$config_dir/claude.env" CLAUDE_CREDENTIALS || true)"
        claude_balance_out=""
        if claude_balance_out="$(fs_balance_claude_credential "$config_dir" "$script_dir")"; then
            if [[ -n "$claude_balance_out" ]]; then
                claude_credentials_resolved="$claude_balance_out"
                claude_credentials_via="balance"
            elif [[ -n "$claude_credentials_config" ]]; then
                claude_credentials_resolved="$claude_credentials_config"
                claude_credentials_via="claude-env"
            fi
        else
            # fs_balance_claude_credential already printed the specific error.
            exit 1
        fi
    fi

    if [[ -n "$claude_credentials_resolved" ]]; then
        fs_reject_unsafe_chars "$claude_credentials_resolved"
        # Resolved to an absolute path at this launcher's own cwd, the same
        # reason fork-sandbox-k8s.sh's own cmd_submit resolves its
        # equivalent before its existence check: a relative path stored
        # verbatim, forwarded across the exec below, would read differently
        # once fork-sandbox-k8s.sh applies its own (different) cwd.
        # The final symlink is kept, not followed: the cluster seat's
        # keeper watches this path, and a mounted Secret updates by
        # swapping the link chain under it (see fs_abs_path_keep_leaf).
        claude_credentials_resolved="$(fs_abs_path_keep_leaf "$claude_credentials_resolved")"
        if [[ "$claude_credentials_via" == "flag" \
            && ! -f "$claude_credentials_resolved" ]]; then
            echo "Error: --claude-credentials names '$claude_credentials_resolved'," >&2
            echo "which does not exist." >&2
            exit 1
        elif [[ "$claude_credentials_via" == "balance" \
            && ! -f "$claude_credentials_resolved" ]]; then
            # The balancer's choice is an operator-authored pool entry,
            # same rule as the explicit flag above: a balanced choice
            # naming a missing file is this run's problem to raise, not
            # to swallow.
            echo "Error: the credential balancer chose '$claude_credentials_resolved'," >&2
            echo "which does not exist. Fix the pool entry in claude.env, or pin" >&2
            echo "--claude-credentials to override the balancer." >&2
            exit 1
        elif [[ "$claude_credentials_via" == "claude-env" \
            && ! -f "$claude_credentials_resolved" ]]; then
            echo "Error: CLAUDE_CREDENTIALS in claude.env names" >&2
            echo "'$claude_credentials_resolved', which does not exist." >&2
            exit 1
        fi
    fi
    # A credential chosen explicitly (not by the balancer, which already
    # skipped cooled-down candidates) is never refused over a usage-limit
    # cooldown -- one warning line, and the launch goes ahead.
    if [[ "$claude_credentials_via" != balance ]] \
        && { [[ "$k8s_runner_mode" == true && "$composed_has_claude_seat" == true ]] \
            || [[ "$k8s_runner_mode" != true && "$harness" == "claude" ]]; }; then
        fs_claude_cooldown_warn_pinned "${claude_credentials_resolved:-default}"
    fi

    # agy seats named by a preset (the flag-named ones were refused earlier).
    for k8s_agy_h in "${preset_agent_harness[@]:-}" "${preset_step_fix_harness[@]:-}"; do
        [[ "$k8s_agy_h" == agy ]] && fs_refuse_agy_k8s
    done
    unset k8s_agy_h

    # Same handoff check the local path applies below, applied here before
    # this run is handed to fork-sandbox-k8s.sh: this script is meant to be
    # blanket-approved, so it is the security boundary regardless of which
    # path a run takes. The handoff becomes the pod's prompt to a model with
    # internet access -- see fs_require_scratch_handoff in
    # fork-sandbox-lib.sh.
    fs_require_scratch_handoff "$handoff_file" || exit 1

    # --session-state, --resume-session and --session-id: the identical
    # check the local path applies further down, run here so a --k8s run
    # refuses exactly what a local run refuses, with the same messages,
    # before anything is submitted to the cluster. See
    # fs_validate_session_flags in fork-sandbox-lib.sh.
    #
    # $harness is the legacy single-leg seat's value -- for a composed
    # (non-legacy-shaped) preset it is a phantom that names no real seat at
    # all, and by this point in a --k8s run it has already been defaulted
    # to "pi" (the k8s-mode default a few hundred lines up, since a
    # composed preset never sets --harness). Passing that phantom value
    # here would validate the wrong seat's capability: the pipeline's own
    # first code step -- the one --session-state actually wires into, per
    # the composed-specific check just above -- already proved to be a
    # claude seat whenever session_state is non-empty, which is the one
    # case this call's capability checks (FS_HARNESS_RESUMABLE/
    # FS_HARNESS_ID_MODE) matter; a "pi" harness has no --resume-session
    # (discover) capability, so an otherwise-valid composed run would be
    # refused here by an accident of the phantom seat's default, never by
    # anything about the real seat. Format/scratch-dir validation
    # (resume_session's regex, session_state's realpath) applies
    # regardless of harness, so the call itself still has to run -- only
    # the harness it is told about needs to be the real one.
    k8s_session_check_harness="$harness"
    if [[ -n "$preset_name" && "$preset_is_legacy_shaped" != true ]]; then
        k8s_session_check_harness="${preset_session_step_harness:-}"
    fi
    session_state="$(fs_validate_session_flags "$k8s_session_check_harness" \
        "$session_state" "$resume_session" "$session_id_arg")" || exit 1
    unset k8s_session_check_harness

    # Unlike fork-sandbox-k8s.sh run, this script generates a branch name
    # when one is not given -- the same convenience --branch has locally.
    # Naming it the way `submit` itself does when --branch is omitted
    # (k8s-<timestamp>) keeps a cluster run's auto-named branches
    # recognizable as cluster runs at a glance, and means `run`'s own
    # --branch requirement is always satisfied by the time this execs: run
    # needs the name up front to poll, fetch and clean up by, and there is
    # no point teaching it to generate one only for this one caller.
    branch="${branch:-k8s-$(date +%Y%m%d-%H%M%S)}"

    # A composed (runner-mode) run takes none of this: it has no legacy
    # single-leg argv to build and does not exec away here at all. It
    # falls straight through this block's closing fi instead, into the
    # same local-path code every ordinary run executes next (dry-run,
    # preset staging, seat resolution, run-dir creation...) -- the whole
    # point of routing it through the one shared runner rather than a
    # second walker. k8s_runner_mode, set above, is what every one of
    # those later stages branches on to swap in pod values instead of
    # host ones; see fs_resolve_harness's own pod branch for the first of
    # them. The intercept that keeps it from making a host clone or
    # starting tmux sits further down, at the point those would run.
    if [[ "$k8s_runner_mode" != true ]]; then
    k8s_argv=(run)
    [[ "$dry_run" == true ]] && k8s_argv+=(--dry-run)
    [[ -n "$k8s_timeout" ]] && k8s_argv+=(--timeout "$k8s_timeout")
    [[ "$k8s_keep" == true ]] && k8s_argv+=(--keep)
    # --review-loop's own validation (a positive integer) is left to
    # fork-sandbox-k8s.sh's cmd_submit, which run below execs into -- it
    # applies the identical check, before any kubectl call, so there is
    # nothing to duplicate here.
    [[ -n "$review_loop_arg" ]] && k8s_argv+=(--review-loop "$review_loop_arg")
    [[ -n "$review_model" ]] && k8s_argv+=(--review-model "$review_model")
    [[ -n "$k8s_endpoint" ]] && k8s_argv+=(--endpoint "$k8s_endpoint")
    [[ -n "$k8s_image" ]] && k8s_argv+=(--image "$k8s_image")
    [[ -n "$k8s_outbox_dir" ]] && k8s_argv+=(--outbox-dir "$k8s_outbox_dir")
    # Forwarded as the raw ref, like --endpoint: fork-sandbox-k8s.sh's
    # cmd_submit resolves it (and refuses it by name if it does not name a
    # commit in the origin repo) before anything is created, so there is
    # nothing to validate here.
    [[ -n "$checkout_ref" ]] && k8s_argv+=(--checkout "$checkout_ref")
    $allow_existing_branch && k8s_argv+=(--allow-existing-branch)
    [[ -n "$services_trust_ref" ]] && k8s_argv+=(--services-trust-ref "$services_trust_ref")
    $no_services && k8s_argv+=(--no-services)
    # Not forwarded: a pod runs no host-side services hook.
    if (( ${#services_env[@]} )); then
        echo "Warning: --services-env is ignored on --k8s: a cluster run has" >&2
        echo "no services hook to pass it to." >&2
    fi
    # Forwarded as the raw string, not the byte count already parsed above:
    # fork-sandbox-k8s.sh does its own parsing, so there is one source of
    # truth per process rather than a cross-process byte count to keep in
    # sync.
    [[ -n "$outbox_max_arg" ]] && k8s_argv+=(--outbox-max "$outbox_max_arg")
    [[ -n "$context_ro" ]] && k8s_argv+=(--context-ro "$context_ro")
    # Forwarded raw: fork-sandbox-k8s.sh's cmd_submit checks the name and,
    # against the cluster, the Secret's labels before anything is created.
    [[ -n "$context_secret" ]] && k8s_argv+=(--context-secret "$context_secret")
    [[ -n "$attach_dir" ]] && k8s_argv+=(--attach-dir "$attach_dir")
    [[ -n "$thread_dir" ]] && k8s_argv+=(--thread-dir "$thread_dir")
    # Forwarded as the raw string, not the compacted-and-validated form the
    # local path produces further down (this dispatch runs ahead of that
    # code, which this exec never reaches): fork-sandbox-k8s.sh's own
    # cmd_submit validates the JSON shape itself, before anything is
    # created, the same way it validates --review-loop's shape rather than
    # this script duplicating that check.
    [[ -n "$task_meta" ]] && k8s_argv+=(--task-meta "$task_meta")
    # --model is forwarded only when set: a model-less pi run is the one
    # legitimate combination (an endpoints install where the pod
    # discovers its model), and run omits an empty --model from its own
    # submit argv the same way -- an empty value at run's parse would be
    # an argument error, not "no model".
    [[ -n "$model" ]] && k8s_argv+=(--model "$model")
    # --session-state was already validated (and resolved to a realpath)
    # above; --resume-session and --session-id were already regex-checked
    # there too, so these are forwarded as given, with nothing left for
    # fork-sandbox-k8s.sh's own cmd_submit to re-validate.
    [[ -n "$session_state" ]] && k8s_argv+=(--session-state "$session_state")
    [[ -n "$resume_session" ]] && k8s_argv+=(--resume-session "$resume_session")
    [[ -n "$session_id_arg" ]] && k8s_argv+=(--session-id "$session_id_arg")
    # Forwarded raw and only when given: fork-sandbox-k8s.sh's cmd_submit
    # resolves them with the same fs_refresh_resolve the local path uses, so
    # the 0.5 default, "0 disables" and the pi refusal are applied there.
    [[ "$refresh_at_given" == true ]] && k8s_argv+=(--refresh-at "$refresh_at_arg")
    [[ -n "$refresh_max_arg" ]] && k8s_argv+=(--refresh-max "$refresh_max_arg")
    # fork-sandbox-k8s.sh's own submit is the one place that cross-checks
    # --pi-args against --harness (a claude run never starts pi, so it
    # refuses the combination there); this dispatch just carries the value
    # through unvalidated, like --review-loop's JSON above.
    [[ -n "$pi_extra_args" ]] && k8s_argv+=(--pi-args "$pi_extra_args")
    [[ -n "$effort_arg" ]] && k8s_argv+=(--effort "$effort_arg")
    # Forwarded whenever resolved to something -- flag, claude-env, or a
    # balancer choice -- so fork-sandbox-k8s.sh's own cmd_submit sees an
    # operator-supplied --claude-credentials and skips its own resolution
    # (and, critically, its own balancer call). See the resolution above
    # for why forwarding unconditionally here is what keeps a configured
    # headroom hook from firing twice in one run.
    [[ -n "$claude_credentials_resolved" ]] && k8s_argv+=(--claude-credentials "$claude_credentials_resolved")
    # --claude-credentials only carries a path, so on its own it would flatten
    # claude_credentials_via to "flag" on the other side of the exec below,
    # even when the value forwarded above actually came from CLAUDE_CREDENTIALS
    # or the balancer -- losing exactly the per-account attribution run.env is
    # meant to carry. These two env vars are this launcher's own internal
    # handoff to fork-sandbox-k8s.sh's cmd_submit, not a documented interface:
    # VIA restores the true source for the record, and RESOLVED tells
    # cmd_submit that the precedence chain -- including the balancer, whose
    # empty result here (falling through to today's default) is
    # indistinguishable from "not asked yet" -- already ran once, so it must
    # not run fs_balance_claude_credential again and invoke the operator's
    # headroom hook a second time for one run.
    export FORK_SANDBOX_CLAUDE_CREDENTIALS_VIA="$claude_credentials_via"
    export FORK_SANDBOX_CLAUDE_CREDENTIALS_RESOLVED=1
    # Unconditional, like --label elsewhere: an empty array is itself the
    # "none given" signal, so the loop simply forwards nothing. Shape and
    # cross-checks (required --reach-probe, granted-namespace match, port
    # agreement) are entirely fork-sandbox-k8s.sh cmd_submit's job, exactly
    # like every other k8s-only flag this dispatch defers to it.
    for k8s_grant_fwd in "${k8s_allow_ns_raw[@]}"; do k8s_argv+=(--allow-namespace "$k8s_grant_fwd"); done
    for k8s_grant_fwd in "${k8s_reach_probe_raw[@]}"; do k8s_argv+=(--reach-probe "$k8s_grant_fwd"); done
    for k8s_grant_fwd in "${k8s_host_alias_raw[@]}"; do k8s_argv+=(--host-alias "$k8s_grant_fwd"); done
    for k8s_grant_fwd in "${k8s_agent_resources_raw[@]}"; do k8s_argv+=(--agent-resources "$k8s_grant_fwd"); done
    # Forwarded raw, like the grant flags: cmd_submit checks the name and the
    # sha before anything is created.
    for k8s_grant_fwd in "${k8s_extra_refs_raw[@]}"; do k8s_argv+=(--extra-ref "$k8s_grant_fwd"); done
    k8s_argv+=(--harness "$harness" --branch "$branch" "$project_path" "$handoff_file")

    # This path ends in exec, which replaces the shell image and discards
    # the EXIT trap the preset staging set -- the same hazard the
    # --keep-session path calls run_cleanup out for near the end of this
    # script -- so the staged bytes are removed inline. The k8s run keeps
    # no run dir and appends no ledger entry, so nothing downstream
    # needed them.
    preset_stage_cleanup
    exec "$script_dir/fork-sandbox-k8s.sh" "${k8s_argv[@]}"
    fi
fi

# k8s_runner_mode excluded here: a composed --k8s run already took (and
# passed) every one of these flags through the --k8s coherence block above,
# and forwards them on to fork-sandbox-k8s.sh run --run-dir further down
# (see that forwarding block, near k8s_step1_harness) exactly as a legacy
# --k8s run does. Without this exclusion a composed run never reaches that
# forwarding at all -- it dies here, on flags --k8s was given expressly to
# carry.
if [[ "$k8s_runner_mode" != true ]] && [[ -n "$k8s_timeout" || "$k8s_keep" == true \
    || -n "$k8s_outbox_dir" || -n "$k8s_endpoint" || -n "$k8s_image" \
    || ${#k8s_allow_ns_raw[@]} -gt 0 || ${#k8s_reach_probe_raw[@]} -gt 0 \
    || ${#k8s_host_alias_raw[@]} -gt 0 || ${#k8s_agent_resources_raw[@]} -gt 0 \
    || -n "$context_secret" ]]; then
    echo "Error: --timeout, --keep, --outbox-dir, --endpoint, --image," >&2
    echo "--allow-namespace, --reach-probe, --host-alias, --agent-resources" >&2
    echo "and --context-secret" >&2
    echo "only apply with --k8s," >&2
    echo "which passes them on to fork-sandbox-k8s.sh run. Add --k8s, or drop" >&2
    echo "the flag. A local sandbox has no namespaces to grant and no Secrets" >&2
    echo "to mount." >&2
    # The preset's endpoint key lands in the same variable --endpoint sets
    # (an explicit flag wins when both are present), so when the preset
    # supplied it, "drop the flag" names a flag the user never passed.
    if [[ -n "$k8s_endpoint" && "$k8s_endpoint_given" != true ]]; then
        echo "(The endpoint '$k8s_endpoint' came from the code seat of" >&2
        echo "preset '$preset_name', not a flag.)" >&2
    fi
    exit 1
fi

if [[ "$k8s_runner_mode" != true && ${#k8s_extra_refs_raw[@]} -gt 0 ]]; then
    echo "Error: --extra-ref only applies with --k8s, which passes it on to" >&2
    echo "fork-sandbox-k8s.sh run. Add --k8s, or drop the flag: a local" >&2
    echo "sandbox clones the project itself and has no pod to push a ref into." >&2
    exit 1
fi

# Validated here, above the dry-run exit, rather than beside the rest of the
# review-loop setup below: --dry-run exists to say whether a flag combination
# is good, so it must not approve one the real run refuses.
if [[ -n "$review_loop_arg" ]]; then
    if [[ ! "$review_loop_arg" =~ ^[1-9][0-9]*$ ]]; then
        echo "Error: --review-loop takes a positive integer — the maximum" >&2
        echo "number of review-then-fix iterations — not '$review_loop_arg'." >&2
        exit 1
    fi
    review_loop_cap="$review_loop_arg"
fi
if [[ -n "$review_model" && "$review_loop_cap" == "0" ]]; then
    echo "Error: --review-model only applies to review legs and requires" >&2
    echo "--review-loop." >&2
    exit 1
fi
if [[ "$review_harness_given" == true && "$review_loop_cap" == "0" ]]; then
    echo "Error: --review-harness only applies to review legs and requires" >&2
    echo "--review-loop." >&2
    exit 1
fi
if [[ -n "$maintainer_loop_arg" ]]; then
    if [[ ! "$maintainer_loop_arg" =~ ^[1-9][0-9]*$ ]]; then
        echo "Error: --maintainer-loop takes a positive integer — the maximum" >&2
        echo "number of maintainer-then-fix iterations — not '$maintainer_loop_arg'." >&2
        exit 1
    fi
    maintainer_loop_cap="$maintainer_loop_arg"
fi
if [[ -n "$maintainer_model" && "$maintainer_loop_cap" == "0" ]]; then
    echo "Error: --maintainer-model only applies to maintainer legs and requires" >&2
    echo "--maintainer-loop." >&2
    exit 1
fi
if [[ "$maintainer_harness_given" == true && "$maintainer_loop_cap" == "0" ]]; then
    echo "Error: --maintainer-harness only applies to maintainer legs and requires" >&2
    echo "--maintainer-loop." >&2
    exit 1
fi
if [[ "$maintainer_loop_cap" != "0" && -z "$maintainer_model" ]]; then
    echo "Error: --maintainer-loop needs a model for its legs -- either" >&2
    echo "--maintainer-model, or in the combined harness/model form" >&2
    echo "(--maintainer-harness pi/moonshotai/kimi-k3). Unlike --review-model" >&2
    echo "there is no default: the maintainer's verdict is the run's last" >&2
    echo "word, so it must come from a model you named." >&2
    exit 1
fi
if [[ -n "$review_base_ref" && "$review_only" != true ]]; then
    echo "Error: --review-base only applies with --review-only or a read-only pipeline." >&2
    exit 1
fi
# A read-only pipeline of one maintain step has no review leg.
if [[ "$review_only" == true && "$preset_ro_multi" != true ]] \
    && [[ "$preset_read_only" != true || "$preset_ro_review" == true ]]; then
    review_loop_cap=1
fi
# FORK_SANDBOX_RUN_SOURCE is a token that ends up in the durable run log,
# not free text: it must be groupable in stats, so it is refused, with a
# clear message, before the run is created. Validated here, above the
# dry-run exit, for the same reason the loop caps are: --dry-run exists
# to say whether a launch is good, so it must not approve one the real
# run refuses. The =~ test runs under LC_ALL=C: in a UTF-8 locale a
# [a-z] range matches accented characters (e.g. 'é'), which the
# recorder's ASCII-only check would then silently reject -- the two
# gates must refuse exactly the same set.
if [[ -n "${FORK_SANDBOX_RUN_SOURCE:-}" ]] \
    && (LC_ALL=C; [[ ! "$FORK_SANDBOX_RUN_SOURCE" =~ ^[a-z][a-z0-9-]{0,31}$ ]]); then
    echo "Error: FORK_SANDBOX_RUN_SOURCE is a provenance token that ends up" >&2
    echo "in the run log, so it must start with a lowercase letter and be" >&2
    echo "only lowercase letters, digits and hyphens, at most 32 chars" >&2
    echo "(^[a-z][a-z0-9-]{0,31}$) -- not '$FORK_SANDBOX_RUN_SOURCE'." >&2
    exit 1
fi

# --network sealed means no network at all, which is the property a caller
# picks it for. The implement leg stays sealed regardless of
# --review-harness -- it holds no credential and has no egress. But if the
# review leg runs under a networked harness, that leg is a separate,
# networked sandbox (see fs_build_sandbox_cmd rev), and the same clone's
# contents go to that harness's model provider. Whether that is acceptable
# is the caller's judgement call, not this script's -- a team whose code
# already reaches that provider through ordinary daily use gains no new
# exposure from the review leg. Every other reach-widening combination this
# script sees is refused outright, not warned about (--sandbox-args
# anything but --unpin-egress, --context-ro outside the scratch root, a
# handoff or project outside its required root); this one is different
# because a networked review leg is often no wider than the caller's
# everyday reach, so warn by name instead and let the caller decide, rather
# than have the seal's whole point leak out through a flag nobody thought
# to cross-check. The reverse is fine and stays silent: a networked
# implement harness reviewed by a sealed review leg adds no exposure the
# run did not already have.
if [[ "$review_harness_given" == true && "$network" == "sealed" \
    && "${review_network:-}" != "sealed" ]]; then
    echo "Warning: the implement leg is sealed -- no network at all -- but" >&2
    echo "--review-harness $review_harness is networked. Its review leg is" >&2
    echo "a separate sandbox and will send the clone's contents to" >&2
    echo "$review_harness's model provider. Proceeding." >&2
fi
# The same seal tradeoff for the maintainer tier: a sealed implement leg is
# fine, a networked maintainer leg widens the run's reach, and that is the
# caller's judgement call for the same reason as above.
if [[ -n "$fix_harness" && "$network" == "sealed" \
    && "${fix_network:-}" != "sealed" ]]; then
    echo "Warning: the implement leg is sealed -- no network at all -- but" >&2
    echo "the preset's review fix seat runs $fix_harness, which is" >&2
    echo "networked. Its fix legs will send the clone's contents to" >&2
    echo "$fix_harness's model provider. Proceeding." >&2
fi
if [[ -n "$mntfix_harness" && "$network" == "sealed" \
    && "${mntfix_network:-}" != "sealed" ]]; then
    echo "Warning: the implement leg is sealed -- no network at all -- but" >&2
    echo "the preset's maintain fix seat runs $mntfix_harness, which is" >&2
    echo "networked. Its fix legs will send the clone's contents to" >&2
    echo "$mntfix_harness's model provider. Proceeding." >&2
fi
if [[ "$maintainer_harness_given" == true && "$network" == "sealed" \
    && "${maintainer_network:-}" != "sealed" ]]; then
    echo "Warning: the implement leg is sealed -- no network at all -- but" >&2
    echo "--maintainer-harness $maintainer_harness is networked. Its" >&2
    echo "maintainer legs are separate sandboxes and will send the clone's" >&2
    echo "contents to $maintainer_harness's model provider. Proceeding." >&2
fi

# --refresh-at / --refresh-max: validation, defaults and the token threshold
# live in fs_refresh_resolve (fork-sandbox-lib.sh), shared with the k8s submit
# path. See the "A run that refreshes itself" section above.
# It sets refresh_at, refresh_enabled, refresh_max, refresh_context_window,
# refresh_threshold_tokens and refresh_ceiling_tokens, which the rest of
# this script reads.
refresh_at="" refresh_max="" refresh_enabled=0
refresh_context_window="" refresh_threshold_tokens="" refresh_ceiling_tokens=""
# A composed run's $model stays empty (see composed_step1_model above), so
# size the step-1 chain against step 1's own seat, not the 1M default.
fs_refresh_resolve "$harness" "$refresh_at_arg" "$refresh_at_given" \
    "$refresh_max_arg" "${composed_step1_model:-$model}" || exit 1

# The resolved model values are what --dry-run prints, so they have to clear
# the shell-safety check before it prints them. The full sweep over every
# generated-runner value still runs below; this is the same check applied
# early to dry-run's own subject, so a model the real run refuses cannot get
# a green light here first.
fs_reject_unsafe_chars "$model" "$review_model" "$review_harness" \
    "$fix_model" "$fix_harness" "$mntfix_model" "$mntfix_harness" || exit 1

# --- Prompt overlay -------------------------------------------------------
# A machine-local directory of prompt fragments, layered onto each generated
# prompt below the environment blocks and above that leg's own task text.
# This script ships the mechanism only -- no fragment for any model lives in
# this repo. See docs/prompt-overlays.md.
#
# Resolved here, above the dry-run exit, for the same reason the model is:
# --dry-run exists to say what a real run would get, so it has to see the
# same overlay a real run would apply.
#
# --prompts-dir names a directory for this run alone. Naming one that does
# not exist is refused outright: silently applying nothing would look
# exactly like a run that used it, and that gap is the failure class this
# project keeps paying to avoid. Left unset, the default directory is
# read only if it happens to exist -- absent is the common case, and it is
# silent on purpose, so a machine with no overlay configured is completely
# unaffected.
if [[ -n "$prompts_dir_arg" ]]; then
    prompt_overlay_dir="$prompts_dir_arg"
    prompt_overlay_explicit=true
else
    prompt_overlay_dir="${FORK_SANDBOX_PROMPTS_DIR:-$config_dir/prompts}"
    prompt_overlay_explicit=false
fi
fs_reject_unsafe_chars "$prompt_overlay_dir" || exit 1

if [[ "$prompt_overlay_explicit" == true && ! -d "$prompt_overlay_dir" ]]; then
    echo "Error: --prompts-dir '$prompt_overlay_dir' does not exist." >&2
    exit 1
fi

# Every leg this run generates a prompt for: the implement leg always, and
# the review and fix legs only under --review-loop. review_loop_cap is
# resolved above, before this section, so a dry run knows this exactly as
# well as a real run does, and reports only the legs that would exist.
prompt_overlay_legs=(implement)
(( review_loop_cap > 0 )) && prompt_overlay_legs+=(review)
# Every fix leg of either loop runs on the implement harness and shares the
# fix header, so the fix overlay is needed when either loop is on. The
# order above is the historical one for the review-loop case; the
# maintainer leg's own overlay comes last, so a no-maintainer leg list is
# unchanged.
(( review_loop_cap > 0 || maintainer_loop_cap > 0 )) && prompt_overlay_legs+=(fix)
(( maintainer_loop_cap > 0 )) && prompt_overlay_legs+=(maintainer)

# Per-leg relative fragment paths (composition order, newline-joined) and
# per-leg content hashes, keyed by leg name. Empty on a machine with no
# overlay directory -- the common case -- which is what makes
# fs_emit_prompt_overlay a no-op below. Declared even when unused so later
# code can index them unconditionally.
declare -A prompt_overlay_fragments=()
declare -A prompt_overlay_sha256=()
prompt_overlay_rev=""
prompt_overlay_matched=false
# Every path considered, across every applicable leg -- used only to build
# the "matched nothing" warning below.
prompt_overlay_all_candidates=()

if [[ -d "$prompt_overlay_dir" ]]; then
    # A model id commonly holds a slash (openai/gpt-4o), and a slash in a
    # filename is a path separator -- replacing every one with '_' both
    # produces a sane file name and removes the only character that could
    # turn a model id into a path outside this directory.
    prompt_overlay_model_frag=""
    [[ -n "$model" ]] && prompt_overlay_model_frag="${model//\//_}"

    for prompt_overlay_leg in "${prompt_overlay_legs[@]}"; do
        # harness/<harness>.md and network/<network>.md (and the legacy
        # harness/pi-local.md name the latter replaces) describe the harness
        # and network THIS leg actually runs under, which can differ from
        # the implement leg's -- --review-harness or --maintainer-harness
        # (or a preset's per-seat harness/network: keys) may seat a
        # differently-harnessed or networked review or maintainer leg on
        # top of the implement leg, and a preset's fix_agent seats a fix
        # leg the same way. Falling back to the implement leg's own
        # harness/network is also the right answer for "implement" itself.
        #
        # "fix" shares one overlay bucket across the review-fix and
        # maintain-fix seats regardless of which harness runs it -- when a
        # preset seats both with different harnesses, this picks the
        # review-fix seat's; that residual bucket-sharing ambiguity is not
        # this round's fix. Preferring fix_harness over mntfix_harness here
        # still beats always falling back to the implement leg's own values,
        # which was simply wrong whenever exactly one fix seat was preset.
        prompt_overlay_leg_harness="$harness"
        prompt_overlay_leg_network="$network"
        case "$prompt_overlay_leg" in
            review)
                if [[ "$review_harness_given" == true ]]; then
                    prompt_overlay_leg_harness="$review_harness"
                    prompt_overlay_leg_network="pinned"
                    [[ "${review_network:-}" == "sealed" ]] \
                        && prompt_overlay_leg_network="sealed"
                fi
                ;;
            maintainer)
                if [[ "$maintainer_harness_given" == true ]]; then
                    prompt_overlay_leg_harness="$maintainer_harness"
                    prompt_overlay_leg_network="pinned"
                    [[ "${maintainer_network:-}" == "sealed" ]] \
                        && prompt_overlay_leg_network="sealed"
                fi
                ;;
            fix)
                if [[ -n "$fix_harness" ]]; then
                    prompt_overlay_leg_harness="$fix_harness"
                    prompt_overlay_leg_network="pinned"
                    [[ "${fix_network:-}" == "sealed" ]] \
                        && prompt_overlay_leg_network="sealed"
                elif [[ -n "$mntfix_harness" ]]; then
                    prompt_overlay_leg_harness="$mntfix_harness"
                    prompt_overlay_leg_network="pinned"
                    [[ "${mntfix_network:-}" == "sealed" ]] \
                        && prompt_overlay_leg_network="sealed"
                fi
                ;;
        esac

        # General first, specific last: a later fragment can override an
        # earlier one. The root-level trio applies to every leg -- a
        # fragment saying how this model should write a commit is as true
        # in the fix leg as in the implement leg -- and the leg-scoped pair
        # narrows it for this leg alone. No glob or family matching --
        # deliberately deferred, see docs/prompt-overlays.md.
        #
        # harness/<harness>.md keys on this leg's own harness, not always
        # the implement leg's -- it has to move with the leg-aware pi-local
        # and network checks right below it, or a leg re-seated onto a
        # different harness collects both its own harness fragment and the
        # implement leg's, two harness-specific fragments at once.
        prompt_overlay_candidates=("all.md" "harness/$prompt_overlay_leg_harness.md")
        # harness/pi-local.md is a legacy candidate name: before the network
        # mode split, a sealed pi run was "--harness pi-local", and an
        # operator's overlay filed under that name must not go silently dead
        # just because the alias now expands before this list is built.
        # Undocumented on purpose -- new overlays should target
        # network/sealed.md (below) instead.
        if [[ "$prompt_overlay_leg_harness" == "pi" \
            && "$prompt_overlay_leg_network" == "sealed" ]]; then
            prompt_overlay_candidates+=("harness/pi-local.md")
        fi
        prompt_overlay_candidates+=("network/$prompt_overlay_leg_network.md")
        [[ -n "$prompt_overlay_model_frag" ]] \
            && prompt_overlay_candidates+=("model/$prompt_overlay_model_frag.md")
        prompt_overlay_candidates+=("$prompt_overlay_leg/all.md")
        [[ -n "$prompt_overlay_model_frag" ]] \
            && prompt_overlay_candidates+=(
                "$prompt_overlay_leg/model/$prompt_overlay_model_frag.md")

        prompt_overlay_all_candidates+=("${prompt_overlay_candidates[@]}")

        prompt_overlay_leg_fragments=()
        prompt_overlay_leg_paths=()
        for prompt_overlay_rel in "${prompt_overlay_candidates[@]}"; do
            if [[ -f "$prompt_overlay_dir/$prompt_overlay_rel" ]]; then
                prompt_overlay_leg_fragments+=("$prompt_overlay_rel")
                prompt_overlay_leg_paths+=("$prompt_overlay_dir/$prompt_overlay_rel")
            fi
        done

        if (( ${#prompt_overlay_leg_fragments[@]} )); then
            prompt_overlay_matched=true
            prompt_overlay_fragments[$prompt_overlay_leg]="$(
                IFS=$'\n'; printf '%s' "${prompt_overlay_leg_fragments[*]}")"
            # A content fingerprint of exactly the bytes about to be
            # inserted for this leg, independent of git state -- the one
            # thing that ties a run to what it actually saw, whether or not
            # the directory is version controlled or clean.
            prompt_overlay_sha256[$prompt_overlay_leg]="$(
                cat -- "${prompt_overlay_leg_paths[@]}" | sha256sum | cut -d' ' -f1)"
        fi
    done

    if [[ "$prompt_overlay_matched" == false && "$prompt_overlay_explicit" == true ]]; then
        # The directory exists but matched nothing, in any leg. Warn only
        # when the caller named it with --prompts-dir: they asked for an
        # overlay and got none, which is the request-that-quietly-does-nothing
        # this mechanism exists to avoid.
        #
        # The DEFAULT directory is silent here on purpose. Holding fragments
        # for one model and running another is the normal way to use this --
        # a machine with only model/<some-small-model>.md would otherwise warn
        # on every run of every other model, which is noise, and noise is how
        # a warning stops being read. --dry-run already reports the fragments
        # a run would get, so the fact stays available where it is wanted.
        echo "Warning: prompt overlay directory '$prompt_overlay_dir' matched" >&2
        echo "no fragment. Looked for:" >&2
        for prompt_overlay_rel in "${prompt_overlay_all_candidates[@]}"; do
            echo "  $prompt_overlay_dir/$prompt_overlay_rel" >&2
        done
    elif [[ "$prompt_overlay_matched" == true ]]; then
        # dir and rev are facts about the run, not about any one leg, so one
        # rev covers every leg's fragments.
        if [[ "$(git -C "$prompt_overlay_dir" rev-parse --is-inside-work-tree \
                2>/dev/null)" == "true" ]]; then
            prompt_overlay_head="$(git -C "$prompt_overlay_dir" rev-parse HEAD 2>/dev/null || true)"
            if [[ -n "$prompt_overlay_head" ]]; then
                # A dirty working tree means the commit named below is not
                # what actually rendered. Recording the plain rev anyway
                # would attribute this run's outcome to a commit that did not
                # produce it -- worse than recording no rev at all, because
                # it looks trustworthy. The check is scoped to this directory
                # alone, not the whole repo, so an unrelated change elsewhere
                # in a larger checkout (a dotfiles repo, say) does not mark it
                # dirty.
                if [[ -n "$(git -C "$prompt_overlay_dir" status --porcelain -- . 2>/dev/null)" ]]; then
                    prompt_overlay_rev="${prompt_overlay_head}-dirty"
                else
                    prompt_overlay_rev="$prompt_overlay_head"
                fi
            fi
        fi
    fi
fi

checkout_sha=""
base_sha=""
return_base_sha=""
upstream=""
upstream_reason=""
if [[ "$review_only" == true ]]; then
    if [[ ! -d "$project_path" ]]; then
        echo "Error: project path '$project_path' is not a directory" >&2
        exit 1
    fi
    review_only_origin_repo="$(fs_repo_toplevel "$project_path")"
    if ! checkout_sha="$(cd "$review_only_origin_repo" && git rev-parse --verify --quiet "$checkout_ref^{commit}")"; then
        echo "Error: --checkout '$checkout_ref' does not name a commit in $review_only_origin_repo." >&2
        exit 1
    fi
    return_base_sha="$checkout_sha"
    # Resolved here, once, in the same repo --checkout was resolved in: a
    # review-only run makes no commits of its own, but the branch it fetches
    # back still deserves an upstream, same as any other run.
    upstream_errf="$(mktemp)"
    upstream="$(fs_resolve_upstream "$review_only_origin_repo" "$checkout_ref" 2>"$upstream_errf")"
    upstream_reason="$(cat "$upstream_errf")"
    rm -f "$upstream_errf"
    if [[ -n "$review_base_ref" ]]; then
        if ! base_sha="$(cd "$review_only_origin_repo" && git rev-parse --verify --quiet "$review_base_ref^{commit}")"; then
            echo "Error: --review-base '$review_base_ref' does not name a commit in $review_only_origin_repo." >&2
            exit 1
        fi
    elif ! base_sha="$(cd "$review_only_origin_repo" && git merge-base "$checkout_ref" HEAD)"; then
        echo "Error: could not compute the merge-base of '$checkout_ref' and HEAD." >&2
        exit 1
    fi
    # A three-dot range silently substitutes its own merge-base. Require the
    # named review base to be an ancestor so the review cannot end up looking
    # at an empty or different range than the caller selected.
    if [[ -n "$review_base_ref" ]] \
        && ! (cd "$review_only_origin_repo" \
            && git merge-base --is-ancestor "$base_sha" "$checkout_sha"); then
        echo "Error: --review-base '$review_base_ref' must be an ancestor of" >&2
        echo "--checkout '$checkout_ref' (the refs have no valid review range)." >&2
        exit 1
    fi
    if [[ "$base_sha" == "$checkout_sha" ]]; then
        echo "Error: nothing to review between $base_sha and $checkout_ref" >&2
        exit 1
    fi
fi

# --session-state, --resume-session and --session-id, validated here rather
# than beside the other path checks below because --dry-run exits before
# those run: a caller asking what a run would do must be told the flag is
# refused, and must be shown the resolved directory. The k8s dispatch above
# already ran this same check, with the same messages, before its own exec
# -- see fs_validate_session_flags in fork-sandbox-lib.sh. A --k8s composed
# run falls through to here too (dry-run, and every other local-path check
# below, run for it exactly as for a local run -- see the comment beside
# "same local-path code every ordinary run executes next" above), so this
# needs the identical composed-vs-phantom-harness substitution the k8s
# dispatch's own call just made, for the identical reason: $harness names
# no real seat for a composed preset, and is defaulted to "pi" for --k8s
# regardless, which would wrongly refuse a claude-seated pipeline's own
# --resume-session.
k8s_session_check_harness="$harness"
if [[ -n "$preset_name" && "$preset_is_legacy_shaped" != true ]]; then
    k8s_session_check_harness="${preset_session_step_harness:-}"
fi
session_state="$(fs_validate_session_flags "$k8s_session_check_harness" \
    "$session_state" "$resume_session" "$session_id_arg")" || exit 1
unset k8s_session_check_harness

# --clone-dir, validated the same way as --session-state just above and for
# the same reason (a directory an unattended session writes into is a
# security boundary), but with no claude-only gate: every harness gets a
# clone, so persisting it is useful on every harness, not just claude's.
if [[ -n "$clone_dir_flag" ]]; then
    clone_dir_flag="$(fs_validate_scratch_dir "$clone_dir_flag" --clone-dir)" || exit 1
fi

# limits.env's RUN_MEMORY_MAX, validated the same way and for the same
# "before --dry-run's exit, before anything is created" reason as
# --session-state and --clone-dir just above: a typo here used to only
# surface deep in the launch, after mktemp -d and the workspace clone had
# already run, leaving debris no stop/status tooling knew about. Systemd's
# own size syntax only: digits with an optional K/M/G/T suffix, or a 1-100
# percentage -- 0 and 0% are refused too, since a zero cap would OOM-kill
# the runner the instant it starts, and an absolute value is bounded to 15
# digits so a value systemd's own (64-bit) size parser would reject cannot
# sail through this check and reach a live -p MemoryMax=... property later.
# The scope-availability probe and the property itself are built later,
# near session_name below, once run_dir exists -- this only validates the
# string, using the already-set $config_dir.
limits_env="$config_dir/limits.env"
run_memory_max=""
if run_memory_max="$(fs_read_env_value "$limits_env" RUN_MEMORY_MAX)"; then
    run_memory_max_invalid=1
    if [[ "$run_memory_max" =~ ^([0-9]+)%$ ]]; then
        pct="${BASH_REMATCH[1]}"
        if (( ${#pct} <= 3 )) && (( 10#$pct >= 1 && 10#$pct <= 100 )); then
            run_memory_max_invalid=0
        fi
    elif [[ "$run_memory_max" =~ ^([0-9]+)([KMGT])?$ ]]; then
        digits="${BASH_REMATCH[1]}"
        if [[ ! "$digits" =~ ^0+$ ]] && (( ${#digits} <= 15 )); then
            run_memory_max_invalid=0
        fi
    fi
    if (( run_memory_max_invalid )); then
        echo "Error: $limits_env sets RUN_MEMORY_MAX='$run_memory_max', which is" >&2
        echo "not a systemd size -- digits with an optional K/M/G/T suffix, or a" >&2
        echo "percentage from 1 to 100, e.g. 8G or 60%." >&2
        exit 1
    fi
fi

# limits.env's RUN_SCOPE, validated the same way and for the same reason as
# RUN_MEMORY_MAX just above: the only recognized value is the exact string
# "off" (disables the per-run systemd scope). Unlike RUN_MEMORY_MAX, a typo
# here (RUN_SCOPE=OFF, =0, =false) would silently leave the scope ON with no
# error -- exactly the host where the operator reached for this knob because
# the scope misbehaves. Refusing anything else at launch catches that.
run_scope_flag=""
if run_scope_flag="$(fs_read_env_value "$limits_env" RUN_SCOPE)" \
        && [[ "$run_scope_flag" != "off" ]]; then
    echo "Error: $limits_env sets RUN_SCOPE='$run_scope_flag', which is not" >&2
    echo "recognized -- the only supported value is 'off' (to disable the" >&2
    echo "per-run systemd scope). Leave the key unset to keep the scope on." >&2
    exit 1
fi

if [[ "$dry_run" == true ]]; then
    ! $no_repo || printf 'no_repo=true\n'
    if [[ -n "$pipeline_spec" ]]; then
        printf 'pipeline=%s\n' "$pipeline_spec"
    elif [[ -n "$preset_name" ]]; then
        printf 'preset=%s\n' "$preset_name"
    fi
    # On a composed pipeline $harness/$model are the phantom implement
    # seat's defaults; step 1 is what actually runs.
    if [[ "$preset_is_legacy_shaped" != true ]]; then
        printf 'harness=%s\nmodel=%s\n' "$composed_step1_harness" "$composed_step1_model"
        # Every seat's own extra arguments, one line per seat that has any --
        # printed from the raw preset_* tables rather than the "s<K>_*"
        # fs_resolve_harness leaves behind, since the seat-resolution loop
        # that populates those has not run yet at this point.
        for ((preset_k = 1; preset_k <= preset_step_count; preset_k++)); do
            preset_k_agent="${preset_step_agent[$preset_k]}"
            preset_k_args="$(preset_agent_args "$preset_k_agent")"
            if [[ -n "$preset_k_args" ]]; then
                printf 's%s_%s=%s\n' "$preset_k" \
                    "$(preset_args_kind "${preset_agent_harness[$preset_k_agent]}")" \
                    "$preset_k_args"
            fi
            if [[ "${preset_step_action[$preset_k]}" != code \
                && "${preset_step_action[$preset_k]}" != plan \
                && "$preset_ro_multi" != true ]]; then
                # Which agent runs this step's fix legs, so a defaulted
                # seat (the last code step's agent) reads resolved.
                printf 's%sfix_agent=%s\n' "$preset_k" \
                    "${preset_step_fix_seat[$preset_k]}"
                preset_k_fix_args="${preset_step_fix_args[$preset_k]:-}"
                if [[ -n "$preset_k_fix_args" ]]; then
                    printf 's%sfix_%s=%s\n' "$preset_k" \
                        "$(preset_args_kind "${preset_step_fix_harness[$preset_k]}")" \
                        "$preset_k_fix_args"
                fi
            fi
        done
        # --k8s's own composed --dry-run listing: the launcher's own
        # composed listing, same as any other --dry-run composed preset,
        # with one addition -- a line per step
        # (and per fix seat) naming the seat the pod will run. No run
        # dir is staged and fork-sandbox-k8s.sh is never called: this
        # listing is everything the launcher itself already knows before
        # either exists, and exits at the SAME place every local dry-run
        # does (below), not a separate one. Legacy --k8s --dry-run is
        # untouched -- it still forwards to fork-sandbox-k8s.sh run
        # --dry-run for its own manifests, at the k8s_argv exec below,
        # never reached for a composed run.
        if [[ "$k8s_runner_mode" == true ]]; then
            printf 'k8s=runner\n'
            for ((k8s_dry_k = 1; k8s_dry_k <= preset_step_count; k8s_dry_k++)); do
                k8s_dry_agent="${preset_step_agent[$k8s_dry_k]}"
                # Resolved the same way composed_step1_model is (and the
                # real run's own per-step seat loop, further down, resolves
                # every step's model): an aliased model (e.g. "sonnet")
                # must print as the id the pod will actually run, not the
                # raw preset value, or --dry-run's own promise ("models the
                # pod will run") is broken for any step past step 1.
                k8s_dry_model="${preset_agent_model[$k8s_dry_agent]}"
                k8s_dry_model_given=false
                [[ -n "$k8s_dry_model" ]] && k8s_dry_model_given=true
                resolve_model k8s_dry_model "$k8s_dry_model_given" \
                    "${preset_agent_harness[$k8s_dry_agent]}" || exit 1
                printf 'k8s_step_%s=%s %s %s\n' "$k8s_dry_k" \
                    "${preset_step_action[$k8s_dry_k]}" \
                    "${preset_agent_harness[$k8s_dry_agent]}" \
                    "$k8s_dry_model"
                if [[ "${preset_step_action[$k8s_dry_k]}" != code \
                    && "${preset_step_action[$k8s_dry_k]}" != plan \
                    && "$preset_ro_multi" != true ]]; then
                    k8s_dry_fix_model="${preset_step_fix_model[$k8s_dry_k]}"
                    k8s_dry_fix_model_given=false
                    [[ -n "$k8s_dry_fix_model" ]] && k8s_dry_fix_model_given=true
                    resolve_model k8s_dry_fix_model "$k8s_dry_fix_model_given" \
                        "${preset_step_fix_harness[$k8s_dry_k]}" || exit 1
                    printf 'k8s_step_%s_fix=%s %s\n' "$k8s_dry_k" \
                        "${preset_step_fix_harness[$k8s_dry_k]}" \
                        "$k8s_dry_fix_model"
                    # The loop's cap, which the seat lines above do not show.
                    printf 'k8s_step_%s_repeat=%s\n' "$k8s_dry_k" \
                        "${preset_step_max[$k8s_dry_k]}"
                fi
            done
        fi
    else
        printf 'harness=%s\nmodel=%s\n' "$harness" "$model"
    fi
    [[ -z "$model_endpoint" ]] || printf 'model_endpoint=%s\n' "$model_endpoint"
    [[ -z "$review_model" ]] || printf 'review_model=%s\n' "$review_model"
    [[ "$review_harness_given" != true ]] || printf 'review_harness=%s\n' "$review_harness"
    if [[ "$maintainer_loop_cap" != "0" ]]; then
        printf 'maintainer_loop=%s\n' "$maintainer_loop_cap"
        printf 'maintainer_model=%s\n' "$maintainer_model"
        [[ "$maintainer_harness_given" != true ]] || printf 'maintainer_harness=%s\n' "$maintainer_harness"
    fi
    [[ "$code_repeat" == "1" ]] || printf 'code_repeat=%s\n' "$code_repeat"
    if [[ -n "$fix_harness" ]]; then
        printf 'fix_harness=%s\nfix_model=%s\n' "$fix_harness" "$fix_model"
    fi
    [[ "$fix_repeat" == "1" ]] || printf 'fix_repeat=%s\n' "$fix_repeat"
    if [[ -n "$mntfix_harness" ]]; then
        printf 'maintainer_fix_harness=%s\nmaintainer_fix_model=%s\n' \
            "$mntfix_harness" "$mntfix_model"
    fi
    [[ "$mntfix_repeat" == "1" ]] || printf 'maintainer_fix_repeat=%s\n' "$mntfix_repeat"
    printf 'prompt_overlay_dir=%s\n' "$prompt_overlay_dir"
    for prompt_overlay_leg in "${prompt_overlay_legs[@]}"; do
        prompt_overlay_leg_csv="${prompt_overlay_fragments[$prompt_overlay_leg]:-}"
        prompt_overlay_leg_csv="${prompt_overlay_leg_csv//$'\n'/,}"
        printf 'prompt_overlay_fragments[%s]=%s\n' \
            "$prompt_overlay_leg" "$prompt_overlay_leg_csv"
    done
    printf 'prompt_overlay_rev=%s\n' "$prompt_overlay_rev"
    printf 'refresh_at=%s\nrefresh_max=%s\n' "$refresh_at" "$refresh_max"
    printf 'outbox_max_bytes=%s\n' "$outbox_max_bytes"
    [[ -z "$session_state" ]] || printf 'session_state=%s\n' "$session_state"
    [[ -z "$resume_session" ]] || printf 'resume_session=%s\n' "$resume_session"
    [[ -z "$session_id_arg" ]] || printf 'session_id=%s\n' "$session_id_arg"
    [[ -z "$clone_dir_flag" ]] || printf 'clone_dir=%s\n' "$clone_dir_flag"
    if [[ "$review_only" == true ]]; then
        printf 'mode=review-only\ncheckout=%s\nbase_sha=%s\nrange=%s...%s\n' \
            "$checkout_ref" "$base_sha" "$base_sha" "$checkout_ref"
    fi
    if (( refresh_enabled )); then
        printf 'refresh_context_window=%s\nrefresh_threshold_tokens=%s\n' \
            "$refresh_context_window" "$refresh_threshold_tokens"
    fi
    exit 0
fi

if ! $no_repo && [[ ! -d "$project_path" ]]; then
    echo "Error: project path '$project_path' is not a directory" >&2
    exit 1
fi
if [[ ! -f "$handoff_file" ]]; then
    echo "Error: handoff file '$handoff_file' not found" >&2
    exit 1
fi
if [[ ! -s "$handoff_file" ]]; then
    echo "Error: handoff file '$handoff_file' is empty. It is the session's" >&2
    echo "whole prompt, so an empty one gives the session nothing to do." >&2
    exit 1
fi

# This script is meant to be blanket-approved, so IT is the security boundary
# (docs/permissions.md), and two of its arguments could otherwise be
# turned into primitives the approval must not hand over:
#
#   - The handoff is READ INTO THE PROMPT of a model with internet
#     access, so an unconstrained path is arbitrary-file-read plus
#     exfiltration. Handoffs live in the scratch dir, where sessions
#     stage them on purpose.
#   - --sandbox-args passes through to claude-sandboxed, where --bind-ro
#     would mount any host path — ~/.ssh, say — into that same sandbox.
#     Only --unpin-egress may pass; the script adds every bind it needs
#     itself.
handoff_real="$("$FS_REALPATH" -m "$handoff_file")"
if [[ "$handoff_real" != "$FS_SCRATCH_ROOT"/* && "$handoff_real" != "$FS_SCRATCH_COMPAT_ROOT"/* ]]; then
    echo "Error: handoff files must live under /var/tmp/claude-scratch/ (or the" >&2
    echo "/tmp/claude-scratch compat symlink) — got '$handoff_real'. The handoff" >&2
    echo "becomes the prompt of a session with internet access, so this path is a" >&2
    echo "security boundary, not a tidiness rule. Stage the document there and" >&2
    echo "rerun." >&2
    exit 1
fi
# forks/ is excluded: it holds what approved scripts mktemp — run dirs, stage
# dirs, and the codex credential staging dir. A handoff there would read a
# file the machinery wrote (the credential above all) into the prompt of a
# session with internet access. Handoffs go in the scratch root.
if [[ "$handoff_real" == "$FS_SCRATCH_ROOT"/forks/* || "$handoff_real" == "$FS_SCRATCH_COMPAT_ROOT"/forks/* ]]; then
    echo "Error: handoff files must not live under the forks/ machinery" >&2
    echo "directory — got '$handoff_real'. forks/ holds run dirs, staging" >&2
    echo "dirs and credential files that approved scripts create; reading one" >&2
    echo "into an internet-connected prompt is the exfiltration this check" >&2
    echo "exists to stop. Stage the handoff in the scratch root itself." >&2
    exit 1
fi
# --context-ro is the reviewed home for the one extra bind a caller may
# need: context a host-side script gathered for the session to read. The
# path constraint is what keeps it from becoming the --bind-ro primitive
# the --sandbox-args check below refuses: /var/tmp/claude-scratch/forks/ holds
# staging directories that approved scripts mktemp on purpose, and nothing
# else — no $HOME, no ~/.ssh, no secrets.
if [[ -n "$context_ro" ]]; then
    context_ro_real="$("$FS_REALPATH" -m "$context_ro")"
    if [[ "$context_ro_real" != "$FS_SCRATCH_ROOT"/forks/* ]]; then
        echo "Error: --context-ro must name a directory under" >&2
        echo "/var/tmp/claude-scratch/forks/ — got '$context_ro_real'. An" >&2
        echo "unattended agent can read the bind, and for most harnesses it has" >&2
        echo "internet too, so which paths may be handed over is a security" >&2
        echo "boundary. Stage the context in a mktemp directory there and rerun." >&2
        exit 1
    fi
    if [[ ! -d "$context_ro_real" ]]; then
        echo "Error: --context-ro directory '$context_ro_real' does not exist." >&2
        exit 1
    fi
    context_ro="$context_ro_real"
fi

# Fixtures have their own staging-root boundary. Unlike --context-ro, they
# must not share forks/: that machinery root also holds live Codex credential
# directories. Fixing their mountpoint and environment variable alone is not
# enough: an arbitrary source directory would still make this a general
# read-only host bind.
if [[ -n "$fixtures_dir" ]]; then
    fixtures_dir="$("$FS_REALPATH" -m "$fixtures_dir")"
    if [[ "$fixtures_dir" != "$FS_SCRATCH_ROOT"/fixtures/* ]]; then
        echo "Error: --fixtures must name a directory under" >&2
        echo "/var/tmp/claude-scratch/fixtures/ — got '$fixtures_dir'. An" >&2
        echo "unattended agent can read the bind, and for most harnesses it has" >&2
        echo "internet too, so which paths may be handed over is a security" >&2
        echo "boundary. This fixture-only root is separate from forks/, which" >&2
        echo "holds run machinery and credentials. Stage fixtures in a mktemp" >&2
        echo "directory there and rerun." >&2
        exit 1
    fi
    if [[ ! -e "$fixtures_dir" ]]; then
        echo "Error: --fixtures directory '$fixtures_dir' does not exist." >&2
        exit 1
    fi
    if [[ ! -d "$fixtures_dir" ]]; then
        echo "Error: --fixtures path '$fixtures_dir' is not a directory." >&2
        exit 1
    fi
fi

# --attach-dir's caller (the postmaster) always names a thread's own
# attachments directory under the mail store, which lives under
# /var/tmp/claude-scratch/ (or the /tmp/claude-scratch compat path) by
# convention -- but the flag itself is a general read-only bind, so it
# gets the same boundary fs_validate_scratch_dir already enforces for
# --session-state and --clone-dir (the whole scratch root, not the
# narrower forks/ and fixtures/ prefixes --context-ro and --fixtures are
# scoped to below -- --attach-dir can reach another run's clone or the
# rest of the mail store, same as those two writable binds can) rather
# than trusting every caller to only ever pass a mail-store path. Unlike
# those two, this bind must already exist and be a directory: it names a
# thread's attachments at read time, not a location a session creates.
if [[ -n "$attach_dir" ]]; then
    attach_dir="$(fs_validate_scratch_dir "$attach_dir" --attach-dir)" || exit 1
    if [[ ! -e "$attach_dir" ]]; then
        echo "Error: --attach-dir directory '$attach_dir' does not exist." >&2
        exit 1
    fi
    if [[ ! -d "$attach_dir" ]]; then
        echo "Error: --attach-dir path '$attach_dir' is not a directory." >&2
        exit 1
    fi
fi
if [[ -n "$thread_dir" ]]; then
    thread_dir="$(fs_validate_scratch_dir "$thread_dir" --thread-dir)" || exit 1
    if [[ ! -e "$thread_dir" ]]; then
        echo "Error: --thread-dir directory '$thread_dir' does not exist." >&2
        exit 1
    fi
    if [[ ! -d "$thread_dir" ]]; then
        echo "Error: --thread-dir path '$thread_dir' is not a directory." >&2
        exit 1
    fi
fi

# The session-state directory is validated above, before the --dry-run exit;
# creating it is what waits until here, so a dry run still creates nothing.
# 0700 for the same reason the codex sessions directory below is: what lands
# in here is the session's whole conversation, and the ambient umask on a
# common host is 022, which would publish every transcript the fleet writes
# to every local account. chmod, not umask, so a directory the caller
# already created is tightened too.
if [[ -n "$session_state" ]]; then
    mkdir -p "$session_state"
    chmod 700 "$session_state"
fi

# A sealed run has no network at all, and --unpin-egress — the one value
# permitted below — is the one flag agent-sandboxed refuses outright. So
# there is nothing this option can legally carry for a sealed run; say so
# here rather than let it fail after the clone.
if [[ -n "$sandbox_args" && "$network" == "sealed" ]]; then
    echo "Error: --sandbox-args does nothing for a sealed run (--network" >&2
    echo "sealed). The only value allowed here is --unpin-egress, and a" >&2
    echo "sealed sandbox refuses it: there is no network to unpin. Drop" >&2
    echo "the flag." >&2
    exit 1
fi
if [[ -n "$sandbox_args" && "$sandbox_args" != "--unpin-egress" ]]; then
    echo "Error: --sandbox-args may only be '--unpin-egress'. Anything else —" >&2
    echo "--bind-ro above all — widens what the sandbox can read, and this" >&2
    echo "script is approved to run unsupervised. Add other binds to the" >&2
    echo "script itself, where they get reviewed." >&2
    exit 1
fi
if [[ ! -x "$formatter" ]]; then
    echo "Error: $formatter is missing or not executable." >&2
    echo "Run install.sh in the fork-sandbox repo." >&2
    exit 1
fi

# --review-loop is a count of iterations, so it must be a whole number and at
# least one. Refuse 0 rather than read it as "no loop": a caller who means that
# leaves the flag off, and a silently accepted 0 makes a typo look like a run
# that reviewed itself. Checked here, with the other flag checks, so a bad
# value fails before anything is created.
# --review-loop and --review-model are validated above, before the dry-run
# exit, so that --dry-run cannot approve a combination the real run refuses.
# The review leg follows the code-review-portable skill, which is also what
# gets bound into the sandbox below. Without it there is no review method to
# point the leg at, and a review leg improvising one is not the reviewed
# quality pass the flag promises. Fail now rather than after the clone.
review_skill_src="$HOME/.claude/skills/code-review-portable"
if (( review_loop_cap > 0 )) && [[ ! -d "$review_skill_src" ]]; then
    echo "Error: --review-loop needs the code-review-portable skill, which is" >&2
    echo "the review leg's method, and $review_skill_src" >&2
    echo "is not there. Run install.sh in the fork-sandbox repo." >&2
    exit 1
fi

# A pod seat's leg wrapper is fork-sandbox-k8s-leg.sh, staged under the
# run dir's own scripts/ -- claude-sandboxed (the local bwrap wrapper
# fs_build_sandbox_cmd's pod branch never even reaches) plays no part in a
# --k8s composed run, so a host that only ever dispatches to the cluster
# should not need it installed.
if [[ "$k8s_runner_mode" != true ]]; then
    fs_require_sandbox_wrapper
fi

# The run dir, the codex auth dir and everything else this run stages live
# under the one scratch root's forks/ directory. Create it now; the
# UserPromptSubmit hook makes it too, but a script cannot assume the hook ran.
mkdir -p /var/tmp/claude-scratch/forks

# Reclaim finished runs' clones on the way in, so the forks root does not
# grow without bound: fork-sandbox-prune.sh --auto, detached and
# best-effort (fs_auto_prune_start never waits for it and never fails), with
# the retention in runs.env's FORK_SANDBOX_RUN_RETENTION_DAYS (0 disables
# it). Not from inside a --k8s pod, which has no forks root of its own,
# and not when the config dir is anything but the login user's own: a test
# suite points it at a temp dir, and must never prune the real forks root.
if [[ "$k8s_runner_mode" != true ]] && fs_config_dir_is_machine_default "$config_dir"; then
    fs_auto_prune_start "$config_dir" "$script_dir/fork-sandbox-prune.sh"
fi

# One block per harness, each resolving its tool and filling the same
# variables. Nothing after this knows which harness it is looking at, so a
# fourth means writing another arm rather than threading one more
# condition through the rest of the script. Everything resolves here,
# before anything is created, so a missing piece fails now rather than in
# a detached tmux session an hour later.
#
#   harness_bin       the tool, as an absolute path. The tmux runner's
#                     PATH is not this script's, so a bare name is not
#                     enough.
#   harness_version   what that binary calls itself, recorded so a result
#                     can be read months later.
#   harness_env_file  a NAME=VALUE file for the run's own secrets, or
#                     empty. claude-sandboxed requires 0600 and refuses to
#                     put a value on any command line.
#   harness_flags     extra sandbox-wrapper flags — binds and PATH.
#   harness_cmd       with harness_exec, the command --exec runs. Without
#                     it, the tool's own flags, which follow the work dir.
#                     Empty for claude, which claude-sandboxed starts by
#                     itself.
#   harness_exec      1 when the harness is a command claude-sandboxed has
#                     to be told to run, 0 when the wrapper starts the
#                     tool itself and takes its flags instead.
#   harness_sandbox_bin
#                     the sandbox wrapper, when it is not claude-sandboxed.
#                     agent-sandboxed for a sealed local-model run: it
#                     drives the same sandbox backend, sealed and with the
#                     model bridged in, and it takes the same bind flags.
#   run_formatter     what renders the output stream, or empty when the
#                     tool does not speak stream-json.
#   usage_source      which reader can total this run's tokens.
harness_bin=""
harness_version=""
harness_env_file=""
harness_sandbox_bin=""
run_formatter="$formatter"
usage_source="$harness"
pi_session_dir=""
# Where the CODING leg's own accounting (near "run_cost=" below) reads
# from. Usually the same as pi_session_dir; differs only once
# --session-state makes the coding leg actually run impl_sandbox_cmd or
# cont_sandbox_cmd instead of the sandbox_cmd review/fix/maintainer legs
# fall back to -- see where each is set, below.
pi_run_session_dir=""

# --review-harness (below) needs the whole block below resolved a second
# time, for a second harness, without the two runs seeing or clobbering
# each other's state -- see fs_resolve_harness just above its case
# statement for how.

if [[ -n "$effort_arg" && "$harness" == agy ]]; then
    # agy-args holds nothing but --effort, so the flag replaces the code
    # seat's value outright rather than appending a second --effort.
    if [[ -n "$agy_extra_args" ]]; then
        echo "fork-sandbox: --effort overrides the code seat's agy-args" >&2
    fi
    agy_extra_args="--effort $effort_arg"
elif [[ -n "$effort_arg" ]]; then
    claude_extra_args="${claude_extra_args:+$claude_extra_args }--effort $effort_arg"
fi

# --claude-args names the claude CLI, which no other harness starts.
if [[ -n "$claude_extra_args" && "$harness" != "claude" ]]; then
    echo "Error: --claude-args passes flags to the claude CLI, which a" >&2
    echo "$harness run never starts. Drop it, or drop --harness $harness." >&2
    exit 1
fi

# --pi-args names pi, which only a pi harness starts (--network sealed or
# not -- both run the pi binary).
if [[ -n "$pi_extra_args" && "$harness" != "pi" ]]; then
    echo "Error: --pi-args passes flags to pi, which a $harness run" >&2
    echo "never starts. Drop it, or use --harness pi." >&2
    exit 1
fi

# --codex-args names codex exec, which no other harness starts.
if [[ -n "$codex_extra_args" && "$harness" != "codex" ]]; then
    echo "Error: --codex-args passes flags to codex exec, which a $harness run" >&2
    echo "never starts. Drop it, or use --harness codex." >&2
    exit 1
fi
codex_extra_argv=()
if [[ -n "$codex_extra_args" ]]; then
    read -r -a codex_extra_argv <<< "$codex_extra_args"
fi

# Where the sandbox's userland comes from. It decides whether the agent CLI
# and node are bound in from this host or supplied by the sandbox itself, and
# every harness arm below needs the answer. Ask before the clone, so a missing
# backend is one line here rather than a failure after a repo has been copied.
#
# A --k8s composed (runner-mode) run has no sandbox backend at all -- the
# pod's own confinement stands in for it -- and a --k8s host need not have
# bwrap or a container CLI installed, so none of this is asked: skip
# straight to the "host" toolchain fs_backend_capabilities itself defaults
# to (the lib's own FS_BACKEND_TOOLCHAIN=host declaration), which keeps
# every "!= host" branch below off, and leave image_toolchain_version
# empty -- a pod run attributes nothing to a local image.
if [[ "$k8s_runner_mode" == true ]]; then
    FS_BACKEND_TOOLCHAIN=host
    image_toolchain_version=""
    # shellcheck disable=SC2034  # read by fs_emit_browser_section in the lib
    FS_BROWSER_DEFER_TO_POD=1
    # Not fs_detect_browser: that function only skips host-chromium
    # detection when FS_BACKEND_TOOLCHAIN != host (image mode), which this
    # branch cannot use as its signal -- a pod run sets host above for
    # unrelated reasons (keeping every OTHER "!= host" branch off). A
    # pod never has whatever chromium/playwright happen to be installed
    # on the --k8s host, so these are set empty directly instead of
    # asking a function that would answer for the wrong machine.
    # shellcheck disable=SC2034  # read by fs_emit_browser_section in the lib
    FS_BROWSER_CHROMIUM=""
    # shellcheck disable=SC2034
    FS_BROWSER_PLAYWRIGHT=""
else
    fs_resolve_backend "$script_dir" || exit 1
    fs_backend_capabilities "$FS_BACKEND_BIN"
    fs_detect_browser

    # For the run record only. In image mode there is no host binary to ask
    # for a version, so name where the toolchain came from instead of
    # inventing one. This reads a backend's own variable, which is a leak --
    # but into a log line, never into a decision, and a backend that does
    # not set it says "unnamed".
    image_toolchain_version="image:${FORK_SANDBOX_CONTAINER_IMAGE:-unnamed}"
fi

# Resolves one harness+network combination (claude, pi/pinned, pi/sealed
# or codex) into a run's worth of command-building state -- the same case
# statement a single-harness run always ran, wrapped so it can run TWICE
# in one invocation: once for the implement harness, and again for
# --review-harness, without either call seeing or overwriting the other's
# result. $1 is the harness name, $2 its model (already resolved by
# resolve_model), $3 a prefix ("impl" or "rev") naming where the output
# lands, $4 the leg's network value ("pinned" or "sealed", or empty --
# empty means "not sealed", same as "pinned").
#
# $rh_harness is never literally "pi-local": every caller has already
# expanded that alias to harness "pi" plus network "sealed". The two
# sub-cases dispatch on a purely-local rh_kind instead, so the case arms
# below -- moved here unchanged from the single-harness block this
# replaced -- keep running the exact bodies they always did; only the
# dispatch key changed from the old literal "pi-local" harness value to
# this function's own harness+network combination. rh_kind never leaks
# outside this function.
#
# Every output is a bash nameref bound to "${prefix}_<name>", so the case
# arms below read and write the exact same bare names (harness_bin,
# harness_cmd, ...) they always did; only the declarations here say which
# prefixed global those names actually resolve to. $model is the one thing
# the old arms read from outside their own scope, so it becomes the local
# $rh_model parameter instead -- everything else below is untouched,
# comments included.
fs_resolve_harness() {
    local rh_harness="$1" rh_model="$2" prefix="$3" rh_network="${4:-}" rh_extra_args="${5:-}"
    local rh_kind="$rh_harness"
    [[ "$rh_harness" == "pi" && "$rh_network" == "sealed" ]] && rh_kind="pi-local"
    # Deliberate word splitting, no quoting support -- the same shape the
    # legacy --pi-args/--codex-args flags have always split their value
    # with (codex_extra_argv, below, still does this for its one remaining
    # reader, fs_strip_impl_codex_args).
    local -a rh_extra_argv=()
    if [[ -n "$rh_extra_args" ]]; then
        read -r -a rh_extra_argv <<< "$rh_extra_args"
    fi

    local -n harness_bin="${prefix}_harness_bin"
    local -n harness_version="${prefix}_harness_version"
    local -n harness_env_file="${prefix}_harness_env_file"
    # shellcheck disable=SC2178  # -n aliases an array here; shellcheck
    # cannot see through the dynamic target name to know that.
    local -n harness_flags="${prefix}_harness_flags"
    # shellcheck disable=SC2178
    local -n harness_cmd="${prefix}_harness_cmd"
    # shellcheck disable=SC2034  # read back via fs_build_sandbox_cmd's own
    # nameref, not by name here -- same false positive as above.
    local -n harness_exec="${prefix}_harness_exec"
    local -n harness_sandbox_bin="${prefix}_harness_sandbox_bin"
    local -n run_formatter="${prefix}_run_formatter"
    local -n usage_source="${prefix}_usage_source"
    # Not part of the old bare-name contract -- these two just record the
    # inputs this call resolved from, so fs_build_sandbox_cmd (which builds
    # a command from "${prefix}_*" alone) can find the harness name and
    # model without a caller having to pass them again.
    # Read back via a differently-named nameref in fs_build_sandbox_cmd,
    # invisible to shellcheck across the function boundary -- same false
    # positive as every nameref in this function.
    # shellcheck disable=SC2034
    local -n out_prefix_harness="${prefix}_harness"
    # shellcheck disable=SC2034
    local -n out_prefix_model="${prefix}_model"
    # shellcheck disable=SC2034  # read by fs_build_sandbox_cmd's claude arm,
    # across the same nameref-name boundary.
    local -n out_prefix_extra_args="${prefix}_extra_args"

    # A --k8s pod seat: there is no sandbox backend and no local harness
    # binary to resolve here -- fork-sandbox-k8s-leg.sh, staged under the
    # run dir's own scripts/, is what fs_build_sandbox_cmd's own pod
    # branch execs, told which harness and model this seat is by
    # --harness/--model. Everything else this function normally resolves
    # (binary paths, env files, flags) means nothing in the pod and is
    # left empty. run_formatter still follows the claude/pi split a local
    # run makes: claude's own result event carries a cost the formatter
    # reads out, pi's does not, so pi gets no formatter here either,
    # exactly as rh_kind == pi resolves it below.
    if [[ "${k8s_runner_mode:-false}" == true ]]; then
        harness_bin="$rh_kind"
        harness_version=""
        harness_env_file=""
        harness_flags=()
        harness_cmd=()
        harness_exec=0
        harness_sandbox_bin=""
        if [[ "$rh_kind" == "claude" ]]; then
            run_formatter="$formatter"
        else
            run_formatter=""
        fi
        usage_source="$rh_kind"
        out_prefix_harness="$rh_kind"
        out_prefix_model="$rh_model"
        out_prefix_extra_args="$rh_extra_args"
        return 0
    fi

    harness_bin=""
    harness_version=""
    harness_env_file=""
    harness_flags=()
    harness_cmd=()
    harness_exec=0
    harness_sandbox_bin=""
    run_formatter="$formatter"
    usage_source="$rh_kind"
    # shellcheck disable=SC2034  # read by fs_build_sandbox_cmd, across the
    # same nameref-name boundary shellcheck cannot see through.
    out_prefix_harness="$rh_kind"
    # shellcheck disable=SC2034
    out_prefix_model="$rh_model"
    # shellcheck disable=SC2034
    out_prefix_extra_args="$rh_extra_args"

    case "$rh_kind" in
    claude)
    # claude-sandboxed resolves and starts claude itself, and has done
    # since before there was more than one harness. Leave it that way:
    # its credential handling is bound up with that path.
    if [[ "$FS_BACKEND_TOOLCHAIN" == host ]]; then
        harness_bin="$(command -v claude 2>/dev/null || true)"
        [[ -n "$harness_bin" ]] || harness_bin="$HOME/.local/bin/claude"
        if [[ -x "$harness_bin" ]]; then
            harness_version="$("$harness_bin" --version 2>/dev/null | head -1 || true)"
        fi
    else
        # The image carries claude; claude-sandboxed invokes it by name.
        harness_bin="claude"
        harness_version="$image_toolchain_version"
    fi
    ;;

pi)
    harness_env_file="$config_dir/pi.env"
    if [[ ! -f "$harness_env_file" ]]; then
        echo "Error: $harness_env_file not found. A pi run reads its" >&2
        echo "OpenRouter key from that file, one NAME=VALUE per line, and" >&2
        echo "claude-sandboxed requires it to be mode 0600 and owned by you:" >&2
        echo "  install -m 600 /dev/null $harness_env_file" >&2
        echo "  \$EDITOR $harness_env_file   # OPENROUTER_API_KEY=..." >&2
        exit 1
    fi

    # Resolving pi, its node and the tree to bind is shared with
    # agent-sandboxed, so it lives in the lib.
    fs_resolve_pi || exit 1
    pi_real="$FS_PI_REAL"
    pi_bin_dir="$FS_PI_BIN_DIR"
    pi_root="$FS_PI_ROOT"
    pi_node="$FS_PI_NODE"

    # Under a host toolchain: /usr is mounted already, anything else needs its
    # own bind, and the bin dir goes on PATH so a repo with no .nvmrc still
    # has a node and an npm. These flags go in before the .nvmrc ones, and
    # claude-sandboxed puts the last --prepend-path first, so a project that
    # pins its own node still wins.
    #
    # Under an image toolchain fs_resolve_pi leaves both empty: there is
    # nothing on this host to bind, and the image's own /usr/local/bin is
    # already on the sandbox PATH.
    if [[ -n "$pi_root" && "$pi_root" != "/usr" ]]; then
        harness_flags+=(--bind-ro "$pi_root")
    fi
    if [[ -n "$pi_bin_dir" ]]; then
        harness_flags+=(--prepend-path "$pi_bin_dir")
    fi

    harness_bin="$pi_real"
    if [[ "$FS_BACKEND_TOOLCHAIN" == host ]]; then
        harness_version="$("${FS_PI_ARGV0[@]}" --version 2>/dev/null | head -1 || true)"
    else
        harness_version="$image_toolchain_version"
    fi
    # pi reads its prompt on stdin, like every other harness. --skill comes
    # later, with the review kit; --mode json and -p come last, from the runner.
    harness_cmd=("${FS_PI_ARGV0[@]}" --provider openrouter --model "$rh_model")
    if (( ${#rh_extra_argv[@]} )); then
        harness_cmd+=("${rh_extra_argv[@]}")
    fi
    harness_exec=1
    # pi speaks plain text, not stream-json, so there is nothing for the
    # formatter to render. The log keeps the raw output instead.
    run_formatter=""
    fs_reject_unsafe_chars "$harness_env_file" "$pi_real" "$pi_node" "$pi_root" "$pi_bin_dir"
    ;;

pi-local)
    # pi against a model you host, in a sandbox with no network at all.
    # agent-sandboxed is the wrapper: it calls sandbox-backend-bwrap
    # sealed, adds the socket bridge that carries the one endpoint in, and
    # resolves pi, generates pi's config and starts pi itself. So this arm
    # names no command and no key — there is nothing to authenticate to —
    # and what follows the clone dir is pi's own flags.
    harness_sandbox_bin="$(command -v agent-sandboxed 2>/dev/null || true)"
    if [[ -z "$harness_sandbox_bin" ]]; then
        harness_sandbox_bin="$HOME/.claude/scripts/agent-sandboxed"
    fi
    if [[ ! -x "$harness_sandbox_bin" ]]; then
        echo "Error: cannot find agent-sandboxed, which runs the sealed" >&2
        echo "local-model sandbox. Run install.sh in the fork-sandbox repo." >&2
        exit 1
    fi
    # Fail before the clone, not after it: agent-sandboxed would refuse the
    # same thing, but by then this script has staged a run directory, cloned
    # the repo and started the services. --model does not stand in for the
    # config file: it names the model. --model-endpoint does: it is the
    # endpoint, handed to agent-sandboxed as its own --endpoint, which wins
    # over model.env's MODEL_ENDPOINT there. The run's other model.env keys
    # still come from the file when it exists.
    if [[ -n "$model_endpoint" ]]; then
        harness_flags+=(--endpoint "$model_endpoint")
    elif [[ ! -f "$config_dir/model.env" ]]; then
        echo "Error: harness pi with network sealed needs an endpoint to" >&2
        echo "talk to. It is a fact about this machine's network, so it" >&2
        echo "lives in a config file:" >&2
        echo "  mkdir -p $config_dir" >&2
        echo "  echo 'MODEL_ENDPOINT=http://your-host:8001/v1' > $config_dir/model.env" >&2
        exit 1
    fi

    # Only for the version record: agent-sandboxed resolves pi again for
    # itself, and binds it, so nothing here has to.
    fs_resolve_pi || exit 1
    harness_bin="$FS_PI_REAL"
    if [[ "$FS_BACKEND_TOOLCHAIN" == host ]]; then
        harness_version="$("${FS_PI_ARGV0[@]}" --version 2>/dev/null | head -1 || true)"
    else
        harness_version="$image_toolchain_version"
    fi
    if [[ -n "$rh_model" ]]; then
        harness_flags+=(--model "$rh_model")
    fi
    # harness_cmd lands after the clone dir, where agent-sandboxed passes
    # argv through to pi -- harness_flags would hit agent-sandboxed's own
    # option parser instead.
    if (( ${#rh_extra_argv[@]} )); then
        harness_cmd+=("${rh_extra_argv[@]}")
    fi
    run_formatter=""
    fs_reject_unsafe_chars "$harness_sandbox_bin" "$FS_PI_REAL" "$FS_PI_NODE"
    # The run's token counts come from pi's session file either way, so the
    # reader is pi's, whichever endpoint served the run.
    usage_source="pi"
    ;;

codex)
    # Every path this arm might resolve, emptied up front: in image mode none
    # of them is set, and they all reach fs_reject_unsafe_chars at the end.
    codex_bin=""; codex_real=""; codex_bin_dir=""; codex_root=""; codex_node=""

    # nvm is a shell function, so a non-interactive PATH usually has no
    # node and no codex. Fall back to where a global npm install under nvm
    # puts it; the last match of the glob wins, which is the newest version
    # for the v1x/v2x names nvm creates.
    #
    # Only under a host toolchain. When the sandbox brings its own userland
    # the host's codex could not execute inside, so there is nothing to look
    # for here and the image supplies it.
    if [[ "$FS_BACKEND_TOOLCHAIN" == host ]]; then
        codex_bin="$(command -v codex 2>/dev/null || true)"
        if [[ -z "$codex_bin" ]]; then
            for cand in "$HOME"/.nvm/versions/node/*/bin/codex; do
                [[ -x "$cand" ]] && codex_bin="$cand"
            done
        fi
        if [[ -z "$codex_bin" ]]; then
            echo "Error: cannot find codex. Install it with:" >&2
            echo "  npm install -g @openai/codex" >&2
            echo "or, on Arch, the openai-codex package." >&2
            exit 1
        fi
    fi
    # Same CODEX_HOME the model cache is read from above. Honouring it in one
    # place and not the other let a run validate its model against one codex
    # home and then authenticate from a different one, so the model check --
    # whose whole job is to fail before the clone -- could pass against an
    # account that is not the one the run uses.
    codex_auth_src="${CODEX_HOME:-$HOME/.codex}/auth.json"
    if [[ ! -f "$codex_auth_src" ]]; then
        echo "Error: $codex_auth_src not found. Sign in on the host first:" >&2
        echo "  codex login" >&2
        exit 1
    fi

    # The sandbox cannot refresh, so check the lifetime here and say so in
    # words, rather than let the run die inside codex as a 401. The token
    # is a JWT: take its payload, undo base64url, and read exp. A payload
    # that will not decode leaves the check silent rather than blocking a
    # run over a format guess.
    codex_exp=""
    codex_jwt="$(jq -r '.tokens.access_token // empty' "$codex_auth_src" \
        | cut -d. -f2 | tr '_-' '/+')"
    if [[ -n "$codex_jwt" ]]; then
        while (( ${#codex_jwt} % 4 )); do codex_jwt+="="; done
        codex_exp="$(printf '%s' "$codex_jwt" | base64 -d 2>/dev/null \
            | jq -r '.exp // empty' 2>/dev/null)"
    fi
    if [[ "$codex_exp" =~ ^[0-9]+$ ]]; then
        codex_mins_left=$(( codex_exp / 60 - $(date +%s) / 60 ))
        if (( codex_mins_left <= 0 )); then
            echo "Error: the codex access token expired. The sandbox cannot" >&2
            echo "refresh it — that is deliberate, because the refresh token is" >&2
            echo "single-use and a sandbox refresh would log the host out. Run:" >&2
            echo "  codex login" >&2
            exit 1
        elif (( codex_mins_left < 60 )); then
            echo "Warning: the codex access token expires in ${codex_mins_left}m;" >&2
            echo "a longer run than that will die when it does." >&2
        fi
    fi

    # How codex gets into the sandbox, which is the one thing the toolchain
    # answer changes here. Everything above -- the credential, its expiry --
    # is data and is the same either way.
    if [[ "$FS_BACKEND_TOOLCHAIN" != host ]]; then
        # The image's codex, found on the sandbox PATH. Nothing to resolve,
        # nothing to bind, and no host node to name: the image's codex runs on
        # the image's node.
        codex_argv0=(codex)
        harness_bin="codex"
        harness_version="$image_toolchain_version"
    else
        # An npm codex is a node script symlinked out of bin/ into
        # lib/node_modules, so the bin dir taken as written and the script
        # taken as resolved name two different trees; bind the one directory
        # that covers both. The sandbox's $HOME is a fresh, disk-backed
        # scratch directory, so an install under ~/.nvm is invisible there
        # without this. A distro
        # package is a native binary under /usr, which is mounted already and
        # needs none of it.
        codex_real="$(readlink -f "$codex_bin")"
        codex_bin_dir="$(readlink -f "$(dirname "$codex_bin")")"
        codex_root="$(dirname "$codex_bin_dir")"
        # The first line is read whole and matched in the shell, not piped
        # into `grep -q`: under pipefail, grep quitting at its first match
        # can leave head failing on a closed pipe (ShellCheck SC2337).
        if [[ "$(head -c 2 "$codex_real" 2>/dev/null)" == '#!' ]] \
            && [[ "$(head -1 "$codex_real" 2>/dev/null)" == *node* ]]; then
            # The shebang is `env node`, so running the script by name would take
            # whatever node the sandbox PATH happens to offer -- the project's
            # pinned one, from a different major version. Name codex's own node
            # instead, and let PATH stay the project's business.
            codex_node="$codex_bin_dir/node"
            if [[ ! -x "$codex_node" ]]; then
                codex_node="$(command -v node 2>/dev/null || true)"
            fi
            if [[ -z "$codex_node" || ! -x "$codex_node" ]]; then
                echo "Error: found codex at $codex_bin but no node to run it with." >&2
                exit 1
            fi
            # One bind covers the lot: under nvm, bin/node and lib/node_modules/...
            # are both inside the version directory. Refuse the case it does not
            # cover rather than guess at a second mount -- a guess that binds too
            # little fails deep inside node, as a missing package.
            if [[ "$codex_real" != "$codex_root"/* ]]; then
                echo "Error: codex resolves to $codex_real, which is outside its" >&2
                echo "node install at $codex_root. This binds that one tree into" >&2
                echo "the sandbox, so an install split across two would lose its" >&2
                echo "dependencies. Install codex with npm -g under nvm." >&2
                exit 1
            fi
        fi

        # /usr is mounted already; anything else needs its own bind. The bin dir
        # goes on PATH so a repo with no .nvmrc still has a node. These flags go
        # in before the .nvmrc ones, and claude-sandboxed puts the last
        # --prepend-path first, so a project that pins its own node still wins.
        if [[ "$codex_root" != "/usr" ]]; then
            harness_flags+=(--bind-ro "$codex_root")
        fi
        harness_flags+=(--prepend-path "$codex_bin_dir")

        # Whether codex is run through its own node or straight, every later use
        # is the same words, so settle it once.
        codex_argv0=("$codex_real")
        [[ -n "$codex_node" ]] && codex_argv0=("$codex_node" "$codex_real")

        harness_bin="$codex_real"
        harness_version="$("${codex_argv0[@]}" --version 2>/dev/null | head -1 || true)"
    fi
    # The credential is built by the runner, into a file this script only
    # names. See the runner for why it is made there and not here. Every
    # codex resolution makes a FRESH directory: --review-harness and
    # --maintainer-harness each resolve a second/third time, so the runner
    # deletes the whole list of them when it ends, not the last one -- a
    # directory left behind is a mode-0600 file holding a live codex access
    # token (see codex_auth_dirs, below).
    codex_auth_dir="$(mktemp -d /var/tmp/claude-scratch/forks/claude-fork-codex.XXXXXX)"
    chmod 700 "$codex_auth_dir"
    codex_auth_dirs+=("$codex_auth_dir")
    harness_env_file="$codex_auth_dir/env"

    #   --json                 events as JSONL, which is where the token
    #                          counts are; codex reports them nowhere else.
    #   --dangerously-bypass…  codex ships its own Landlock and seccomp
    #                          sandbox, which cannot nest inside bwrap's
    #                          user namespace. Ours is the boundary here,
    #                          and two half-working ones are worse than
    #                          one that holds.
    #   --ignore-rules         codex otherwise loads execpolicy .rules
    #                          files FROM THE CHECKOUT. The clone is
    #                          untrusted content by design, and a rules
    #                          file in it steers the tool. No container
    #                          closes that; not reading them does.
    #   -                      read the prompt from stdin, said out loud
    #                          rather than left to a default.
    harness_cmd=("${codex_argv0[@]}" exec --json
                 --dangerously-bypass-approvals-and-sandbox --ignore-rules)
    if [[ -n "$rh_model" ]]; then
        harness_cmd+=(--model "$rh_model")
    fi
    # Each seat's own codex-args, resolved by the caller into $rh_extra_args
    # above -- see fs_strip_impl_codex_args for the one legacy fallback leg
    # that must still remove the implement seat's suffix from a borrowed
    # command.
    if (( ${#rh_extra_argv[@]} )); then
        harness_cmd+=("${rh_extra_argv[@]}")
    fi
    harness_cmd+=(-)
    # shellcheck disable=SC2034  # read by fs_build_sandbox_cmd via its own
    # nameref -- see fs_resolve_harness's declarations, above.
    harness_exec=1
    # codex speaks its own JSONL, not claude's stream-json, so the
    # formatter has nothing it can render.
    run_formatter=""
    fs_reject_unsafe_chars "$codex_bin" "$codex_auth_src" "$codex_auth_dir" \
        "$codex_real" "$codex_bin_dir" "$codex_root" "$codex_node"
    ;;

agy)
    # Google's Antigravity CLI, the harness Gemini models run best in. A
    # local-only harness this round (--k8s refuses it above). The key is a
    # Gemini API key in agy.env, and it NEVER enters the sandbox: one proxy
    # per run (fork-sandbox-agy-proxy.py, started by the runner) reads it on
    # the host and adds it to every request, and the sandbox gets a fixed
    # placeholder key and a base URL on the bridged loopback port (see
    # fs_build_sandbox_cmd and docs/agy.md). NEVER the operator's Google
    # login either: agy's own sign-in state (~/.gemini, a keyring, ADC) is
    # not bound or passed, and agy.env may carry only the two keys in
    # FS_AGY_ENV_KEYS. All of it checked before anything is cloned. Under
    # account profiles the key file is the resolved profile's
    # PROFILE_<name>_AGY_ENV, and the machine-wide agy.env is not read.
    agy_env_src="${account_agy_env:-$config_dir/agy.env}"
    fs_agy_check_env_file "$agy_env_src" || exit 1
    # The proxy reads agy.env itself and holds it to claude-sandboxed's old
    # --env-file rules; say so here, before the clone, rather than in a log.
    if [[ -L "$agy_env_src" ]] \
        || [[ "$("$FS_STAT" -c '%u' -- "$agy_env_src")" != "$(id -u)" ]] \
        || (( 8#$("$FS_STAT" -c '%a' -- "$agy_env_src") & 0077 )); then
        echo "Error: $agy_env_src must be a regular file owned by you, mode 0600" >&2
        echo "or stricter: it holds the Gemini API key. Run: chmod 600 '$agy_env_src'" >&2
        exit 1
    fi
    if ! command -v python3 >/dev/null 2>&1; then
        echo "Error: an agy run needs python3 on this host: the per-run proxy that" >&2
        echo "keeps the Gemini key out of the sandbox is a Python script." >&2
        exit 1
    fi
    # The sandbox reaches the proxy through a --bridge. Sealed, that is part
    # of every backend's contract; pinned, only a backend declaring
    # pinned_bridge=1 carries one. Without it the key would have to go in,
    # which no agy leg is allowed, so refuse by name.
    if [[ "$rh_network" == sealed ]]; then
        harness_flags+=(--seal-egress)
    elif [[ "$FS_BACKEND_PINNED_BRIDGE" != 1 ]]; then
        echo "Error: --harness agy needs a sandbox backend that carries --bridge in" >&2
        echo "pinned mode, and $FS_BACKEND_BIN does not declare pinned_bridge=1." >&2
        echo "An agy leg reaches its key proxy only through a bridge; the key" >&2
        echo "itself never enters the sandbox. Use --network sealed, or the bwrap" >&2
        echo "or container backend." >&2
        exit 1
    fi
    # --sandbox-args reaches every seat's command, and claude-sandboxed
    # refuses --bridge beside --unpin-egress: an unpinned sandbox's own
    # route would make the bridge moot. Every agy leg would then exit at
    # once with only a generic "no result event", so refuse by name here.
    if [[ "$sandbox_args" == --unpin-egress ]]; then
        echo "Error: --sandbox-args --unpin-egress cannot be used with an agy seat." >&2
        echo "An agy leg reaches its key proxy through a --bridge, and the sandbox" >&2
        echo "wrapper refuses a bridge in an unpinned sandbox. Drop the flag, or" >&2
        echo "move every seat off agy." >&2
        exit 1
    fi
    if [[ "$FS_BACKEND_TOOLCHAIN" == host ]] && ! command -v socat >/dev/null 2>&1; then
        echo "Error: an agy run needs socat: the sandbox reaches its key proxy" >&2
        echo "through a bridge, which is built from it." >&2
        exit 1
    fi
    agy_seat_present=true
    # Set by fs_build_sandbox_cmd once the run dir exists: the generated env
    # file holding the placeholder key and the bridged base URL.
    harness_env_file=""
    if [[ -z "$rh_model" ]]; then
        echo "Error: an agy run needs --model (hydrogen, neon, carbon, or a slug" >&2
        echo "from \`agy models\`). Without one agy would pick its own default" >&2
        echo "model, which is not one of the Gemini 4 tiers." >&2
        exit 1
    fi
    agy_real=""
    if [[ "$FS_BACKEND_TOOLCHAIN" == host ]]; then
        agy_real="$(command -v agy 2>/dev/null || true)"
        [[ -n "$agy_real" ]] || agy_real="$HOME/.local/bin/agy"
        if [[ ! -x "$agy_real" ]]; then
            echo "Error: cannot find agy. Install the Antigravity CLI:" >&2
            echo "  curl -fsSL https://antigravity.google/cli | bash" >&2
            exit 1
        fi
        agy_real="$(readlink -f "$agy_real")"
        # One static binary, so one file to bind, unless /usr has it already.
        if [[ "$agy_real" != /usr/* ]]; then
            harness_flags+=(--bind-ro "$agy_real")
        fi
        harness_bin="$agy_real"
        harness_version="$("$agy_real" --version 2>/dev/null | head -1 || true)"
    else
        agy_real="agy"
        harness_bin="agy"
        harness_version="$image_toolchain_version"
    fi
    #   --settings             session-only settings, never written: this is
    #                          how the Gemini API-key provider is chosen
    #                          without a settings.json in the sandbox home.
    #   --model                a slug; agy exits non-zero on an unknown one
    #                          rather than falling back.
    #   --output-format stream-json
    #                          NDJSON init/step_update/result events: the
    #                          result carries the status, turns and usage.
    #   --dangerously-skip-permissions
    #                          the sandbox is the permission boundary. Note
    #                          agy soft-denies an unapproved action and exits
    #                          0, which is why success is the result's status,
    #                          never the exit code (fs_agy_error).
    # env AGY_CLI_DISABLE_AUTO_UPDATE=true: agy otherwise spawns a background
    # self-update on every start, which pinned egress does not block. Only
    # the literal "true" works; "1"
    # and "TRUE" are ignored (observed with agy 1.5.20). Set on the command,
    # not as a wrapper flag: claude-sandboxed has no --setenv, and the env
    # file holds exactly the placeholder key and the base URL.
    # No -p: it takes its prompt as an ARGUMENT, and the prompt is a handoff
    # of any size. With a non-tty stdin agy runs in print mode and reads the
    # prompt from stdin, like every other harness here.
    harness_cmd=(env AGY_CLI_DISABLE_AUTO_UPDATE=true
                 "$agy_real" --settings '{"modelProvider":"gemini"}'
                 --model "$rh_model" --output-format stream-json
                 --dangerously-skip-permissions)
    # The seat's own agy-args (or --effort on an agy code seat): only ever
    # `--effort <level>`. The preset parser holds agy-args to that already;
    # this second check is the one every route to an agy leg passes, since
    # some agy flags (--remote-agent, --add-dir, --log-file, ...) would undo
    # the sandbox's guarantees. A bare tier slug plus --effort is how agy
    # composes a suffixed model (gemini-4-neon + low runs gemini-4-neon-low).
    if (( ${#rh_extra_argv[@]} )); then
        if (( ${#rh_extra_argv[@]} != 2 )) \
            || [[ "${rh_extra_argv[0]}" != --effort ]] \
            || ! fs_effort_ok "${rh_extra_argv[1]}"; then
            echo "Error: an agy seat's arguments may only be '--effort <level>'" >&2
            echo "($FS_EFFORT_LEVELS), not '$rh_extra_args'." >&2
            exit 1
        fi
        harness_cmd+=("${rh_extra_argv[@]}")
    fi
    # shellcheck disable=SC2034  # read by fs_build_sandbox_cmd via its own
    # nameref -- see fs_resolve_harness's declarations, above.
    harness_exec=1
    # agy's NDJSON is not claude's stream-json; the log keeps it raw.
    run_formatter=""
    fs_reject_unsafe_chars "$agy_env_src" "$agy_real"
    ;;
    esac

    [[ -n "$harness_version" ]] || harness_version="unknown"
    fs_reject_unsafe_chars "$harness_bin" "$harness_version"
}

# Which Claude credential a claude leg reads: --claude-credentials, else
# CLAUDE_CREDENTIALS in claude.env, else a launcher-balanced choice from an
# operator-configured pool (CLAUDE_CREDENTIAL_POOL + CLAUDE_HEADROOM_HOOK,
# see fs_balance_claude_credential), else today's default
# ($HOME/.claude/.credentials.json, falling back to the Keychain on macOS).
# One process-wide fact, not scoped per leg -- there is no case where review
# or maintainer should authenticate as a different account than implement,
# so this resolves once rather than through fs_resolve_harness's per-prefix
# namerefs.
claude_credentials_config="$(fs_read_env_value "$config_dir/claude.env" CLAUDE_CREDENTIALS || true)"
# Gates the existence check below (a claude.env-wide default must not abort
# a run that never reads it) and the balancer (a pure-pi run must never
# invoke the operator's headroom hook -- hook invocation is observable, and
# this run has no claude leg to balance a credential for). Same test used
# below for the inbox hook.
#
# A read-only pipeline whose only step is a maintain step seats nothing on
# the implement role at all: preset_impl_agent above is set to that step's
# agent only so the read-only translation has a seat to describe, but the
# one leg this run actually makes runs on the maintainer role (resolved
# separately below), not the implement one. $harness/$model still carry
# whatever that agent's own (possibly flag-overridden-away) definition
# says, so counting them here would blame -- or credit -- a leg that never
# runs, up to invoking the credential balancer for a run that never touches
# claude at all.
impl_seat_is_phantom=false
[[ "$preset_read_only" == true && "$preset_ro_review" != true ]] \
    && impl_seat_is_phantom=true
has_claude_leg=false
if { [[ "$harness" == "claude" ]] && [[ "$impl_seat_is_phantom" != true ]]; } \
    || [[ "$review_harness" == "claude" || "$maintainer_harness" == "claude" \
        || "$fix_harness" == "claude" || "$mntfix_harness" == "claude" ]] \
    || [[ "$k8s_runner_mode" == true && "$composed_has_claude_seat" == true ]]; then
    has_claude_leg=true
fi

# A composed --k8s run already resolved claude_credentials_resolved/via,
# above, against composed_has_claude_seat rather than the phantom
# $harness this block reads -- re-running it here would both get the
# wrong answer (composed_has_claude_seat, not has_claude_leg's own
# $harness-based test, already folded into has_claude_leg just above, but
# this block's OWN "elif $has_claude_leg" arm calls
# fs_balance_claude_credential again) and invoke the operator's headroom
# hook a second time for one run, which fs_balance_claude_credential's own
# header calls out as the one thing never to do.
if [[ "$k8s_runner_mode" != true ]]; then
claude_credentials_via="default"
claude_credentials_resolved="$claude_credentials"
if [[ "$account_profile_via" != none ]]; then
    # Account profiles: the resolution before the model checks already
    # chose and existence-checked the credential (docs/account-profiles.md).
    claude_credentials_resolved="$FS_PROFILE_CLAUDE_CRED"
    claude_credentials_via="$FS_PROFILE_CLAUDE_VIA"
elif (( FS_PROFILES_ACTIVE )); then
    # Profiles are configured but this run's real seats need no Claude
    # login (e.g. an all-pi composed pipeline; has_claude_leg can still be
    # true from the phantom $harness). The machine-wide balancer must not
    # run under profiles: claude.env carries the hook but, by design, no
    # pool, so it would refuse a valid launch.
    :
elif [[ -n "$claude_credentials" ]]; then
    claude_credentials_via="flag"
elif $has_claude_leg; then
    # Called unconditionally, not gated on claude_credentials_config being
    # empty -- fs_balance_claude_credential also validates that
    # CLAUDE_CREDENTIALS and the pool keys are not BOTH set, so a
    # misconfigured claude.env is refused loudly rather than having the pin
    # silently win.
    claude_balance_out=""
    if claude_balance_out="$(fs_balance_claude_credential "$config_dir" "$script_dir")"; then
        if [[ -n "$claude_balance_out" ]]; then
            claude_credentials_resolved="$claude_balance_out"
            claude_credentials_via="balance"
        elif [[ -n "$claude_credentials_config" ]]; then
            claude_credentials_resolved="$claude_credentials_config"
            claude_credentials_via="claude-env"
        fi
    else
        # fs_balance_claude_credential already printed the specific error.
        exit 1
    fi
elif [[ -n "$claude_credentials_config" ]]; then
    claude_credentials_resolved="$claude_credentials_config"
    claude_credentials_via="claude-env"
fi

if [[ -n "$claude_credentials_resolved" ]]; then
    fs_reject_unsafe_chars "$claude_credentials_resolved"
    # Resolved to an absolute path now, at the launcher's own cwd, the same
    # way --context-ro and --fixtures are above: a detached run's run.sh
    # execs later under tmux's -c "$origin_repo", not the launcher's cwd, so
    # a relative path stored verbatim would read a different file depending
    # on --foreground. Checked for existence here too, so a typo fails
    # before the clone, the branch and the tmux session are created, not
    # deep inside fs_read_claude_credential after all of that already exists.
    # The final symlink is kept, not followed: a composed --k8s run
    # forwards this path to the seat's keeper, and a local run's live-sync
    # loop reads it too, so a credential that updates by swapping a
    # symlink chain (a mounted Secret) stays followed -- see
    # fs_abs_path_keep_leaf. A path that is not a symlink is unchanged.
    claude_credentials_resolved="$(fs_abs_path_keep_leaf "$claude_credentials_resolved")"
    if [[ "$claude_credentials_via" == "flag" ]]; then
        # An explicit --claude-credentials is the operator naming a
        # specific file by hand -- fail loud rather than silently drop it,
        # even on a --harness pi run that will never read it.
        if [[ ! -f "$claude_credentials_resolved" ]]; then
            echo "Error: --claude-credentials names '$claude_credentials_resolved'," >&2
            echo "which does not exist." >&2
            exit 1
        fi
    elif [[ "$claude_credentials_via" == "balance" ]] \
        && [[ ! -f "$claude_credentials_resolved" ]]; then
        # The balancer's choice is an operator-authored pool entry, same
        # rule as the explicit flag above: a balanced choice naming a
        # missing file is this run's problem to raise, not to swallow.
        echo "Error: the credential balancer chose '$claude_credentials_resolved'," >&2
        echo "which does not exist. Fix the pool entry in claude.env, or pin" >&2
        echo "--claude-credentials to override the balancer." >&2
        exit 1
    elif [[ "$claude_credentials_via" == "claude-env" ]] && $has_claude_leg \
        && [[ ! -f "$claude_credentials_resolved" ]]; then
        # CLAUDE_CREDENTIALS in claude.env is a machine-wide default this
        # run did not ask for by name, so gate it on whether any leg of
        # THIS run reads a Claude credential at all ($has_claude_leg,
        # computed above). Ungated, a claude.env naming a path that later
        # moves aborts even a --harness pi run, which never reads a Claude
        # credential in the first place -- the blast radius is every run
        # on the machine, for a file only claude legs read.
        echo "Error: CLAUDE_CREDENTIALS in claude.env names" >&2
        echo "'$claude_credentials_resolved', which does not exist." >&2
        exit 1
    fi
fi
# A credential chosen explicitly (not by the balancer, which already skipped
# cooled-down candidates) is never refused over a usage-limit cooldown --
# one warning line, and the launch goes ahead.
if $has_claude_leg && [[ "$claude_credentials_via" != balance ]]; then
    fs_claude_cooldown_warn_pinned "${claude_credentials_resolved:-default}"
fi
fi

# Every codex credential directory this run's resolutions create, in order.
# The generated runner deletes all of them when it ends (run_cleanup) --
# see the codex arm of fs_resolve_harness for why the list and not one.
codex_auth_dirs=()
# Whether any seat this run resolves is agy, and where its key lives. The
# runner starts one key proxy for the whole run when it is (and none when it
# is not); see the agy arm of fs_resolve_harness.
agy_seat_present=false
agy_env_src=""
if [[ "$impl_seat_is_phantom" == true ]]; then
    # No leg runs on the implement role for this shape (see
    # impl_seat_is_phantom above) -- initialize its resolved state the same
    # empty way fs_resolve_harness itself would, without running its
    # harness-specific resolution, which can demand config (a pi.env, a
    # codex login) for a harness nothing here will ever invoke.
    impl_harness_bin=""; impl_harness_version=""; impl_harness_env_file=""
    # shellcheck disable=SC2034  # read by fs_build_sandbox_cmd across the
    # nameref-name boundary, the same false positive fs_resolve_harness's
    # own namerefs hit for these same names.
    impl_harness_flags=()
    impl_harness_cmd=()
    # shellcheck disable=SC2034
    impl_harness_exec=0
    impl_harness_sandbox_bin=""; impl_run_formatter="$formatter"
    impl_usage_source=""
    # shellcheck disable=SC2034
    impl_harness=""
    # shellcheck disable=SC2034
    impl_model=""
    # shellcheck disable=SC2034
    impl_extra_args=""
else
    # At most one of these three is non-empty here: the flag-vs-harness
    # checks above (--claude-args needs harness claude, etc.) already
    # refused any other combination, so picking by $harness never drops one
    # meant for a different harness.
    impl_extra_args_in=""
    case "$harness" in
        claude) impl_extra_args_in="$claude_extra_args" ;;
        pi) impl_extra_args_in="$pi_extra_args" ;;
        codex) impl_extra_args_in="$codex_extra_args" ;;
        agy) impl_extra_args_in="$agy_extra_args" ;;
    esac
    fs_resolve_harness "$harness" "$model" impl "$network" "$impl_extra_args_in"
fi
# Compatibility copy: the run record (run.env, the generated runner) and
# the review-loop accounting below still read these bare names -- moving
# THEM onto "impl_"/"rev_" is per-leg accounting, a later commit's job, not
# this refactor's. harness_flags/harness_cmd/harness_exec are NOT copied
# back: nothing reads them bare any more, since fs_build_sandbox_cmd below
# reads "${prefix}_harness_flags" etc. directly, and the review-kit skill
# loop just below was updated to write into "impl_harness_cmd" for the
# same reason. The "impl_*" names only exist as the namerefs above wrote
# them into being, so shellcheck has no literal assignment to point at --
# SC2154 here is a false positive of the same dynamic-name pattern
# fs_resolve_harness itself uses.
# shellcheck disable=SC2154
{
    harness_bin="$impl_harness_bin"
    harness_version="$impl_harness_version"
    harness_env_file="$impl_harness_env_file"
    harness_sandbox_bin="$impl_harness_sandbox_bin"
    run_formatter="$impl_run_formatter"
    usage_source="$impl_usage_source"
}

# --review-harness resolves a second time here, before anything is
# created, for the same reason the implement harness resolves above: a
# missing credential or binary fails now, in one message, rather than an
# hour into the run when the first review leg starts and finds its
# OpenRouter key or its codex login missing. Without this, an
# implement-pi + review-claude run would do the whole (possibly
# expensive) coding leg, then die at the very first review leg with
# nothing to show for it -- precisely the failure "fail before the clone"
# exists to prevent for the implement harness alone.
# The legacy seats' extra arguments. A named fix seat whose agent is the
# code seat's own follows the code seat's effective value, a --claude-args/
# --pi-args/--codex-args override included -- unless --harness overrode the
# code seat, which leaves the fix seat the preset's. Any other seat carries
# its own agent's arguments as the preset gave them. --pi-args also reaches
# every separately built pi seat that has none of its own: it always has,
# unlike --claude-args/--codex-args.
fs_legacy_seat_args() {
    local seat_harness="$1" seat_args="$2" seat_agent="${3:-}"
    if [[ -n "$seat_args" && -n "$seat_agent" \
        && "$seat_agent" == "${preset_impl_agent:-}" \
        && "$seat_harness" == "$harness" \
        && "${preset_impl_overridden:-false}" != true ]]; then
        printf '%s' "${impl_extra_args_in:-}"
    elif [[ -z "$seat_args" && "$seat_harness" == pi ]]; then
        printf '%s' "$pi_extra_args"
    else
        printf '%s' "$seat_args"
    fi
}
if [[ -n "$fix_harness" ]]; then
    fs_resolve_harness "$fix_harness" "$fix_model" fxr "$fix_network" \
        "$(fs_legacy_seat_args "$fix_harness" "$fix_extra_args" "${preset_review_fix_name:-}")"
fi
if [[ -n "$mntfix_harness" ]]; then
    fs_resolve_harness "$mntfix_harness" "$mntfix_model" fxm "$mntfix_network" \
        "$(fs_legacy_seat_args "$mntfix_harness" "$mntfix_extra_args" "${preset_maintain_fix_name:-}")"
fi
if [[ "$review_harness_given" == true ]]; then
    fs_resolve_harness "$review_harness" "$review_model" rev "$review_network" \
        "$(fs_legacy_seat_args "$review_harness" "$review_extra_args")"
fi

# Same for the maintainer harness when --maintainer-harness named one.
# (It cannot be named without --maintainer-loop, which always carries a
# model, so this always has a model to resolve with.)
if [[ "$maintainer_harness_given" == true ]]; then
    fs_resolve_harness "$maintainer_harness" "$maintainer_model" mnt "$maintainer_network" \
        "$(fs_legacy_seat_args "$maintainer_harness" "$mnt_extra_args")"
fi

# run.env/summary.json's flat harness/harness_version/model fields, read by
# the run log's ledger and its `stats --by model` grouping as plain fact.
# For every ordinary run these are just $harness/$harness_version/$model.
# A maintain-only read-only pipeline is the one exception: its implement
# seat is phantom (impl_seat_is_phantom above) and never runs a leg, so
# those three still name the phantom seat's own definition -- the maintainer
# seat is the one leg that actually runs, and the record must name that one
# instead.
record_harness="$harness"
record_harness_version="$harness_version"
record_model="$model"
if [[ "$impl_seat_is_phantom" == true ]]; then
    record_harness="$maintainer_harness"
    record_harness_version="$mnt_harness_version"
    record_model="$maintainer_model"
fi

# A composed (non-legacy-shaped) preset has no single code/review/maintain
# seat for the five fixed calls above to resolve, so it gets its own
# resolution loop instead: one fs_resolve_harness call per step, into
# "s<K>_*" (fs_resolve_harness is nameref-generic on its prefix argument,
# so this collides with nothing the fixed prefixes above use), plus a
# second call into "s<K>fix_*" for whichever steps carry a fix seat
# (review and maintain -- a code step has none). Like the fixed calls, it
# fails before the clone.
if [[ "$preset_is_legacy_shaped" != true ]]; then
    for ((preset_k = 1; preset_k <= preset_step_count; preset_k++)); do
        preset_k_agent="${preset_step_agent[$preset_k]}"
        # Every fixed seat above resolves its model through resolve_model
        # (alias file + codex cache validation) before fs_resolve_harness
        # ever sees it; a composed step's model must go through the same
        # gate, or a preset agent's alias (e.g. "sonnet") reaches the
        # sandbox command unresolved while the identical agent inside a
        # legacy-shaped preset gets the real model id, and a bad codex
        # model id on a composed step survives to the clone instead of
        # failing here the way every other seat's does.
        preset_k_model="${preset_agent_model[$preset_k_agent]}"
        preset_k_model_given=false
        [[ -n "$preset_k_model" ]] && preset_k_model_given=true
        resolve_model preset_k_model "$preset_k_model_given" \
            "${preset_agent_harness[$preset_k_agent]}" || exit 1
        fs_resolve_harness "${preset_agent_harness[$preset_k_agent]}" \
            "$preset_k_model" "s${preset_k}" \
            "${preset_agent_network[$preset_k_agent]}" \
            "$(preset_agent_args "$preset_k_agent")"
        if [[ "${preset_step_action[$preset_k]}" != code \
            && "${preset_step_action[$preset_k]}" != plan \
            && "$preset_ro_multi" != true ]]; then
            preset_k_fix_model="${preset_step_fix_model[$preset_k]}"
            preset_k_fix_model_given=false
            [[ -n "$preset_k_fix_model" ]] && preset_k_fix_model_given=true
            resolve_model preset_k_fix_model "$preset_k_fix_model_given" \
                "${preset_step_fix_harness[$preset_k]}" || exit 1
            fs_resolve_harness "${preset_step_fix_harness[$preset_k]}" \
                "$preset_k_fix_model" "s${preset_k}fix" \
                "${preset_step_fix_network[$preset_k]}" \
                "${preset_step_fix_args[$preset_k]:-}"
        fi
    done
fi

# A composed pipeline's "impl" seat is phantom; record step 1, the leg the
# run starts on. pi-local folds to "pi" as every other seat's record does.
# s1_* are written through the seat loop's namerefs, which shellcheck cannot see.
# shellcheck disable=SC2154
if [[ "$preset_is_legacy_shaped" != true ]]; then
    record_harness="$s1_harness"
    [[ "$record_harness" == "pi-local" ]] && record_harness="pi"
    record_harness_version="$s1_harness_version"
    record_model="$s1_model"
fi

# The single spine every run walks: one set of parallel arrays, 1-indexed by
# pipeline step, populated from EITHER the composed preset's own step list
# (preset_step_*, parsed above) OR the legacy-translated scalars
# (code_repeat/review_loop_cap/maintainer_loop_cap, final as of the
# review-only fold-in near the top of this file) -- never both for the same
# run. run_step_kind speaks run_leg's own kind vocabulary directly
# ("maintainer", not the parser's "maintain") so a future caller never
# juggles two names for the same step. run_step_idx is the empty string for
# a legacy-translated step (today's fixed-name resolution, byte-identical)
# or "s<K>" for a composed step (the seat-resolution loop just above).
# run_step_cap is the loop cap for review/maintainer or the repeat count for
# code. run_step_prompt is left empty here -- it names a prompt file that
# does not exist yet at this point in the launcher; whichever step builds
# per-step prompt files fills it in once they do. run_step_kind, run_step_cap
# and run_step_count are read below by the pipeline.json block and by the
# walker emitted into run.sh, which drives every run, legacy and composed
# alike.
#
# A function (not inline) so a --k8s pod run can call it with the same
# pod-resolved preset/legacy-scalar state the local path already built
# above, instead of a second copy of this compiler -- see fs_write_pipeline_json,
# fs_stage_inbox, fs_render_leg_prompts and fs_emit_run_sh_preamble just
# below for the rest of the launcher's own functions. Writes the run_step_*
# globals every caller below reads; declare -g, not plain declare, is what
# keeps them visible outside this function.
fs_compile_run_steps() {
run_step_count=0
declare -ga run_step_kind=()
declare -ga run_step_idx=()
declare -ga run_step_cap=()
declare -ga run_step_prompt=()
if [[ "$preset_is_legacy_shaped" != true ]]; then
    run_step_count="$preset_step_count"
    for ((preset_k = 1; preset_k <= preset_step_count; preset_k++)); do
        case "${preset_step_action[$preset_k]}" in
            code)
                run_step_kind[preset_k]="code"
                run_step_cap[preset_k]="${preset_step_repeat[$preset_k]:-1}"
                ;;
            review)
                run_step_kind[preset_k]="review"
                run_step_cap[preset_k]="${preset_step_max[$preset_k]}"
                ;;
            maintain)
                run_step_kind[preset_k]="maintainer"
                run_step_cap[preset_k]="${preset_step_max[$preset_k]}"
                ;;
            plan)
                run_step_kind[preset_k]="plan"
                run_step_cap[preset_k]=1
                ;;
        esac
        run_step_idx[preset_k]="s${preset_k}"
        run_step_prompt[preset_k]=""
    done
else
    run_step_k=1
    # --review-only runs one review leg over an existing branch and has no
    # coding leg (enforced further up, and skipped at run time by every
    # reader of review_only) -- so the spine must not claim one either, or
    # the walk that reads this array will launch a coding leg --review-only
    # promised never to run.
    if [[ "$review_only" != true ]]; then
        run_step_kind[run_step_k]="code"
        run_step_idx[run_step_k]=""
        run_step_cap[run_step_k]="${code_repeat:-1}"
        run_step_prompt[run_step_k]=""
        run_step_k=$(( run_step_k + 1 ))
    fi
    if [[ "$review_loop_cap" != "0" ]]; then
        run_step_kind[run_step_k]="review"
        run_step_idx[run_step_k]=""
        run_step_cap[run_step_k]="$review_loop_cap"
        run_step_prompt[run_step_k]=""
        run_step_k=$(( run_step_k + 1 ))
    fi
    if [[ "${maintainer_loop_cap:-0}" != "0" ]]; then
        run_step_kind[run_step_k]="maintainer"
        run_step_idx[run_step_k]=""
        run_step_cap[run_step_k]="$maintainer_loop_cap"
        run_step_prompt[run_step_k]=""
        run_step_k=$(( run_step_k + 1 ))
    fi
    run_step_count=$(( run_step_k - 1 ))
fi
}
fs_compile_run_steps

# Who cleans up this run's history, for the coding/continuation/fix prompts
# below: "maintainer" when the pipeline's LAST step is a maintain step, so a
# tidy-history leg on that step's seat runs after it approves; "integrator"
# (every other shape, including a maintain step that is not last) when
# nothing in the run rewrites history and whoever integrates the branch
# reshapes it by hand. A read-only run has no coding or fix prompt to tell
# either way, but the value is still well-defined for it.
history_owner=integrator
if [[ "$mode" != review-only ]] \
    && (( run_step_count > 0 )) \
    && [[ "${run_step_kind[run_step_count]}" == maintainer ]]; then
    history_owner=maintainer
fi

# A composed preset's own per-step model/harness values (resolved by the
# seat-resolution loop above into "s<K>_*"/"s<K>fix_*") reach this same
# generated run.sh via the %q-quoted serialization loop further down, just
# like the fixed-seat scalars the sweep below already covers -- so they
# need the same sweep, or a preset-supplied name that the legacy path would
# have refused sails through a composed one instead.
composed_step_sweep_values=()
if [[ "$preset_is_legacy_shaped" != true ]]; then
    for ((preset_k = 1; preset_k <= preset_step_count; preset_k++)); do
        preset_k_model_var="s${preset_k}_model"
        preset_k_harness_var="s${preset_k}_harness"
        preset_k_extra_args_var="s${preset_k}_extra_args"
        composed_step_sweep_values+=(
            "${!preset_k_model_var}" "${!preset_k_harness_var}" "${!preset_k_extra_args_var}"
        )
        if [[ "${preset_step_action[$preset_k]}" != code \
            && "${preset_step_action[$preset_k]}" != plan \
            && "$preset_ro_multi" != true ]]; then
            preset_k_fix_model_var="s${preset_k}fix_model"
            preset_k_fix_harness_var="s${preset_k}fix_harness"
            preset_k_fix_extra_args_var="s${preset_k}fix_extra_args"
            composed_step_sweep_values+=(
                "${!preset_k_fix_model_var}" "${!preset_k_fix_harness_var}"
                "${!preset_k_fix_extra_args_var}"
            )
        fi
    done
fi

# Check every value that goes into the generated runner or the run record
# before anything is created, so a bad name cannot leave a clone behind on
# the way out.
fs_reject_unsafe_chars "$project_path" "$handoff_file" "$branch" "$checkout_ref" \
    "$model" "$review_model" "$review_harness" "$maintainer_model" \
    "$maintainer_harness" "$fix_model" "$fix_harness" "$mntfix_model" \
    "$mntfix_harness" "$claude_extra_args" "$sandbox_args" \
    "$fix_extra_args" "$mntfix_extra_args" \
    "${composed_step_sweep_values[@]}"

# --task-meta never enters the generated runner -- it is written straight to
# a file in the run dir -- so the check it needs is JSON validity, not shell
# safety. Compacting to one line here also normalizes whatever whitespace
# the caller's JSON carried. Validate before anything is created, so a typo
# fails at once.
if [[ -n "$task_meta" ]]; then
    if ! task_meta="$(printf '%s' "$task_meta" \
        | jq -ce 'if type == "object" then . else halt_error end' 2>/dev/null)"; then
        echo "Error: --task-meta must be one valid JSON object, e.g." >&2
        echo "  --task-meta '{\"kind\":\"implement\",\"difficulty\":3}'" >&2
        echo "See sandbox-run-log.py's header for the recommended fields." >&2
        exit 1
    fi
fi
if [[ "$review_only" == true && -z "$task_meta" ]]; then
    task_meta='{"kind":"review"}'
fi

if $no_repo; then
    # No project: no origin repo, no branch, nothing to fetch back. The
    # work dir is created further down; its starting commit is base_sha.
    origin_repo=""
    branch=""
else
origin_repo="$(fs_repo_toplevel "$project_path")"
branch="${branch:-sandbox-$(date +%Y%m%d-%H%M%S)}"
fi

fs_reject_unsafe_chars "$origin_repo" "$branch"
# --allow-existing-branch skips this: fast-forward-only is enforced at
# fetch-back time instead (the runner's own non-force refspec), which is
# the property a continuation actually needs -- the branch being already
# there is the point, not a collision. See that flag's own comment, above.
$allow_existing_branch || $no_repo || fs_check_branch_free "$origin_repo" "$branch"

# The clone starts at the origin repo's HEAD, so that is what the session's
# commits are measured against later. --checkout moves that start point, and
# moves the base with it, so a session that reviews a pull request head and
# commits nothing still leaves the repo exactly as it was. Resolve the ref
# here, in the user's own repo: a clone carries refs/heads and refs/tags only,
# so a commit held under a private ref namespace has no name inside it.
# A repo with no commits has nothing to clone and nothing to branch from.
if [[ -n "$checkout_ref" ]]; then
    if [[ "$review_only" != true ]]; then
        if ! checkout_sha="$(cd "$origin_repo" && \
            git rev-parse --verify --quiet "$checkout_ref^{commit}")"; then
            echo "Error: --checkout '$checkout_ref' does not name a commit in" >&2
            echo "$origin_repo. The ref is resolved there, not in the clone, so" >&2
            echo "fetch it into that repo first." >&2
            exit 1
        fi
        base_sha="$checkout_sha"
        return_base_sha="$checkout_sha"
    fi
    # The review range base is used to build review prompts, but the return
    # path must measure changes from the commit the clone actually checked
    # out. In particular, an unchanged review-only clone must be removable
    # even when the reviewed range has pre-existing commits.
elif $no_repo; then
    : # base_sha is set when the empty work dir is created
elif ! base_sha="$(cd "$origin_repo" && git rev-parse HEAD 2>/dev/null)"; then
    echo "Error: '$origin_repo' has no commits yet, so there is nothing to" >&2
    echo "clone. Make a first commit and try again." >&2
    exit 1
else
    checkout_sha="$base_sha"
    return_base_sha="$base_sha"
fi

# Resolved once, here, in the origin repo -- not in the clone, and not later
# when the branch comes back, since HEAD can move while the run is in
# flight. --review-only resolved its own above, in review_only_origin_repo;
# skip so this does not clobber it.
if [[ "$review_only" != true ]] && ! $no_repo; then
    upstream_errf="$(mktemp)"
    upstream="$(fs_resolve_upstream "$origin_repo" "$checkout_ref" 2>"$upstream_errf")"
    upstream_reason="$(cat "$upstream_errf")"
    rm -f "$upstream_errf"
fi

$no_repo || fs_warn_if_dirty "$project_path" "$origin_repo"

# run.sh's body is fork-sandbox-runner.sh's exact bytes, `cat`-ed in below
# rather than copied, so a local run and a --k8s pod run share one walker.
# Fail before any run dir exists rather than mid-generation.
runner_script_src="$script_dir/fork-sandbox-runner.sh"
if [[ ! -r "$runner_script_src" ]]; then
    echo "Error: $runner_script_src is missing. It is the shared pipeline" >&2
    echo "walker every run.sh is generated from. Run install.sh in the" >&2
    echo "fork-sandbox repo." >&2
    exit 1
fi

# A --k8s composed run stages its own copy of every script the pod's
# run.sh needs beside itself (below, once run_dir exists) -- the pod
# mounts only run_dir, never this host's install, so anything run.sh
# sources or execs has to travel with it. Checked for readability here,
# before any run dir exists, the same shape as the runner-source check
# just above.
if [[ "$k8s_runner_mode" == true ]]; then
    for k8s_pod_script_src in fork-sandbox-lib.sh fork-sandbox-refresh.sh \
        fork-sandbox-format.sh fork-sandbox-k8s-leg.sh; do
        if [[ ! -r "$script_dir/$k8s_pod_script_src" ]]; then
            echo "Error: $script_dir/$k8s_pod_script_src is missing. A --k8s" >&2
            echo "composed run stages it into the pod's own run directory." >&2
            echo "Run install.sh in the fork-sandbox repo." >&2
            exit 1
        fi
    done
fi

# Everything about this run lives under one directory. The clone and narrow,
# purpose-built inbox, outbox, and Codex-session subdirectories are the only
# pieces mounted into a sandbox; the log, handoff, summary, and directory as a
# whole stay out of its reach.
run_dir="$(mktemp -d /var/tmp/claude-scratch/forks/claude-fork-sandbox.XXXXXX)"
fs_reject_unsafe_chars "$run_dir"

# An agy run's key proxy, laid out now that the run dir exists (the runner
# starts it). The socket gets a mode-0700 directory of its own, because a
# bridge binds the socket's whole directory into the sandbox (read-only): it
# must hold nothing but the socket. The sandbox's env file is generated
# here and holds exactly the non-secret placeholder key and the bridged base
# URL -- the operator's agy.env is never bound or handed to a sandbox.
agy_proxy_dir=""
agy_proxy_sock=""
agy_sandbox_env=""
if [[ "$agy_seat_present" == true ]]; then
    agy_proxy_dir="$run_dir/agy-proxy"
    agy_proxy_sock="$agy_proxy_dir/proxy.sock"
    agy_sandbox_env="$run_dir/agy-sandbox.env"
    mkdir -m 700 "$agy_proxy_dir"
    install -m 600 /dev/null "$agy_sandbox_env"
    printf 'GEMINI_API_KEY=%s\nGOOGLE_GEMINI_BASE_URL=http://127.0.0.1:%s\n' \
        "$FS_AGY_PLACEHOLDER_KEY" "$FS_AGY_BRIDGE_PORT" > "$agy_sandbox_env"
fi

# runner_script_dir is where run.sh's own preamble points $script_dir at
# (fs_emit_run_sh_preamble, far below). A local run points it at its own
# launch-time snapshot of this checkout's scripts/ (see the else arm below);
# a --k8s pod has no install to source from at all, only whatever run_dir's
# own mount carries. fs_build_sandbox_cmd's pod branch
# (which fires long before fs_emit_run_sh_preamble does, as each step's
# sandbox_cmd is built) reads this same variable for the leg wrapper's own
# path, so it is set here, as early as run_dir itself, rather than beside
# the preamble call where a purely-local reading of "set once, used once"
# would otherwise put it.
if [[ "$k8s_runner_mode" == true ]]; then
    mkdir -p "$run_dir/scripts"
    cp -- "$script_dir/fork-sandbox-lib.sh" "$script_dir/fork-sandbox-refresh.sh" \
        "$script_dir/fork-sandbox-format.sh" "$script_dir/fork-sandbox-k8s-leg.sh" \
        "$run_dir/scripts/"
    runner_script_dir="$run_dir/scripts"
    # Every claude seat's run_formatter was already resolved against the
    # OLD $formatter (this host's own install path, from long before
    # run_dir existed to point at instead) by the seat-resolution loop
    # above -- fs_resolve_harness's pod branch has no way to know the
    # right path any earlier, since runner_script_dir could not be set
    # until a run_dir existed for it to name. Re-pointed here instead of
    # moving run_dir's own creation earlier, which would reorder every
    # local run too. Only claude seats carry a non-empty run_formatter in
    # the first place (pi's own output has nothing for the formatter to
    # read), so a pi seat's already-empty value is left alone.
    k8s_fmt_fixup="$runner_script_dir/fork-sandbox-format.sh"
    [[ -n "$impl_run_formatter" ]] && impl_run_formatter="$k8s_fmt_fixup"
    for ((k8s_fmt_k = 1; k8s_fmt_k <= preset_step_count; k8s_fmt_k++)); do
        k8s_fmt_var="s${k8s_fmt_k}_run_formatter"
        [[ -n "${!k8s_fmt_var}" ]] && printf -v "$k8s_fmt_var" '%s' "$k8s_fmt_fixup"
        k8s_fmt_fix_var="s${k8s_fmt_k}fix_run_formatter"
        if [[ -n "${!k8s_fmt_fix_var:-}" ]]; then
            printf -v "$k8s_fmt_fix_var" '%s' "$k8s_fmt_fixup"
        fi
    done
else
    # A local run executes a private snapshot of the scripts it was launched
    # from, taken here and never refreshed. The checkout these scripts live
    # in is live infrastructure -- install.sh symlinks ~/.claude/scripts into
    # it, and a pull or merge moves it under every run in flight -- while a
    # run keeps launching helpers for hours (review, fix and maintain legs,
    # refresh continuations, the run log at the very end). Without this a
    # checkout that moves mid-run gives that run old callers and new helpers.
    # The whole directory, not a list: a list drifts the first time someone
    # adds a helper, and a missed file fails only mid-run. cp -a keeps
    # pi-sandboxed's relative link to agent-sandboxed intact within the copy.
    scripts_snapshot="$run_dir/scripts"
    mkdir -p "$scripts_snapshot"
    if ! cp -a -- "$script_dir/." "$scripts_snapshot/"; then
        echo "Error: could not snapshot $script_dir into $scripts_snapshot." >&2
        exit 1
    fi
    # agent-sandboxed (and pi-sandboxed, which links to it) finds the sandbox's
    # pi configuration at <its own resolved dir>/../pi-agent, so the snapshot
    # needs that sibling at <run-dir>/pi-agent or every pi leg runs bare.
    if [[ -d "$script_dir/../pi-agent" ]]; then
        if ! cp -a -- "$script_dir/../pi-agent" "$run_dir/pi-agent"; then
            echo "Error: could not snapshot $script_dir/../pi-agent into $run_dir/pi-agent." >&2
            exit 1
        fi
    fi
    runner_script_dir="$scripts_snapshot"
    # Everything below that names a helper -- the formatter, each leg's
    # sandbox wrapper, the run-log writer, the hooks staged into the inbox,
    # the in-sandbox script farm -- resolves into the snapshot, not into
    # $script_dir or the ~/.claude/scripts farm that links to it. The
    # formatter and the per-seat wrapper paths were resolved long before
    # run_dir existed (the seat-resolution loop above), so they are
    # re-pointed here, the same way the --k8s arm re-points the formatter.
    for snap_var in $(compgen -A variable | grep -E '(^|_)(run_)?formatter$|(^|_)harness_sandbox_bin$'); do
        [[ "${!snap_var@a}" != *[aA]* ]] || continue
        printf -v "$snap_var" '%s' "$(fs_snapshot_path "${!snap_var}")"
    done
    unset snap_var
fi

# The task metadata rides beside the run, where sandbox-run-log.py picks it
# up at the end. The run dir as a whole is never bound into the sandbox, so
# the session cannot see or edit this file.
if [[ -n "$task_meta" ]]; then
    printf '%s\n' "$task_meta" > "$run_dir/task-meta.json"
fi
# The run's provenance, when the launching shell declared one:
# sandbox-run-log.py reads it back as the record's `source`. Same absence
# convention as task-meta.json -- no file when the variable is unset or
# empty, which the recorder reads as "no declaration". Written here, by
# THIS shell, not from the generated runner: the runner executes in the
# tmux server's environment, which does not necessarily carry the
# launcher's variables, and the token must reflect what the launching
# shell declared.
if [[ -n "${FORK_SANDBOX_RUN_SOURCE:-}" ]]; then
    printf '%s\n' "$FORK_SANDBOX_RUN_SOURCE" > "$run_dir/run-source"
fi
# The preset's provenance, when the run was launched with one: its name, the
# machine-local file it came from and a hash of the definition's bytes at
# launch --
# the compiled result (harness, models, loop caps) is already in the run
# record, so what needs pinning is which document produced it. Same absence
# convention as prompt-overlay.json: no file when no preset, and
# sandbox-run-log.py reads that as "no preset key".
if [[ -n "$preset_name" ]]; then
    # The definition's own bytes, AS LAUNCHED: the staged copy made beside
    # the parse -- before backend resolution, the clone's base and the
    # prompt overlays, and so before any edit of the live file could race
    # them -- is moved in here, and preset_sha256 was computed over that
    # same file, so preset.json's sha256 identifies the bytes that
    # compiled this run. The copy is also what record runs at run END
    # archives from, since by then the preset may have been edited again:
    # it is the only archive source that cannot race that edit, and
    # sandbox-run-log.py archives it under this sha256, deduplicated for
    # free by that key.
    mv -- "$preset_staged_bytes" "$run_dir/preset.yaml"
    # A --pipeline run has no file; its spec is recorded instead.
    jq -n \
        --arg name "$preset_name" \
        --arg file "$preset_file" \
        --arg pipeline "$pipeline_spec" \
        --arg sha256 "$preset_sha256" \
        'if $pipeline == "" then {name: $name, file: $file, sha256: $sha256}
         else {name: $name, pipeline: $pipeline, sha256: $sha256} end' \
        > "$run_dir/preset.json"
fi
# --review-brief's text, staged into the run dir: the prompt renderer reads
# this copy, and a --k8s composed run's pushed run dir carries it too.
if [[ -n "$review_brief_file" ]]; then
    review_brief_copy="$run_dir/review-brief.md"
    cp -- "$review_brief_file" "$review_brief_copy"
fi
# --finalize-script, staged the same way: the runner runs this copy, in the
# sandbox locally and in the leg container on --k8s (the run dir is pushed).
if [[ -n "$finalize_script_file" ]]; then
    cp -- "$finalize_script_file" "$run_dir/finalize.sh"
fi
# The prompt overlay's provenance, beside the run for the same reason: what
# was applied has to be queryable later, not just present in the rendered
# prompts. dir and rev are facts about the run; fragments and sha256 vary
# per leg, since review/all.md need not be what fix/all.md is. Written only
# when at least one leg matched something -- a run with no prompts
# directory, or one that matched nothing anywhere, writes no file, and
# sandbox-run-log.py reads that as "no prompt_overlay key", exactly like a
# run made before this mechanism existed. A leg that matched nothing (or
# never ran, absent --review-loop) gets no key under "legs" either.
if [[ "$prompt_overlay_matched" == true ]]; then
    prompt_overlay_legs_json="{}"
    for prompt_overlay_leg in "${prompt_overlay_legs[@]}"; do
        prompt_overlay_leg_frags="${prompt_overlay_fragments[$prompt_overlay_leg]:-}"
        [[ -n "$prompt_overlay_leg_frags" ]] || continue
        prompt_overlay_leg_frags_arr=()
        readarray -t prompt_overlay_leg_frags_arr <<<"$prompt_overlay_leg_frags"
        prompt_overlay_leg_json="$(jq -n \
            --arg sha256 "${prompt_overlay_sha256[$prompt_overlay_leg]}" \
            '{fragments: $ARGS.positional, sha256: $sha256}' \
            --args "${prompt_overlay_leg_frags_arr[@]}")"
        prompt_overlay_legs_json="$(jq \
            --argjson leg "$prompt_overlay_leg_json" \
            --arg name "$prompt_overlay_leg" \
            '.[$name] = $leg' <<<"$prompt_overlay_legs_json")"
    done
    jq -n \
        --arg dir "$prompt_overlay_dir" \
        --arg rev "$prompt_overlay_rev" \
        --argjson legs "$prompt_overlay_legs_json" \
        '{dir: $dir, rev: (if $rev == "" then null else $rev end), legs: $legs}' \
        > "$run_dir/prompt-overlay.json"
fi
# pipeline.json: the ordered, resolved step array for a preset run, legacy-
# shaped or composed -- action, seat harness/model, repeat, network (only
# when sealed), and the fix seat (harness/model/repeat) unless it is the
# first code step's own seat with no repeat. Nothing reads this file yet; a
# later step's ledger keys off it, so the content has to be right now even
# without a reader. Steps are
# appended 0-indexed (JSON convention) from the 1-indexed run_step_* arrays
# the compile point above built -- the pi-local model-discovery backfill
# below has to agree with that indexing when it patches step 0's model in
# place. Written only for a preset run, matching preset.json/
# prompt-overlay.json's own "no file when there is nothing to say" rule.
#
# A function, like fs_compile_run_steps above: $1 is the output path, so a
# --k8s pod run writes to its own staged run dir's pipeline.json through
# the same code a local run uses, rather than a second copy of this
# resolution. Reads the run_step_*/preset_*/s<K>_* state already resolved
# above; writes no global of its own.
fs_write_pipeline_json() {
    local pipeline_json_out="$1"
    if [[ -n "$preset_name" ]]; then
    pipeline_steps_json="[]"
    # A null "fix" means "the first code step's seat" to every reader
    # (fork-sandbox-k8s.sh's timeout budget falls back to the implement
    # harness), so a defaulted fix seat is written out whenever the default
    # -- the LAST code step's agent -- is not that first code step's.
    pipeline_first_code_agent=""
    for ((preset_k = 1; preset_k <= preset_step_count; preset_k++)); do
        if [[ "${preset_step_action[$preset_k]}" == code ]]; then
            pipeline_first_code_agent="${preset_step_agent[$preset_k]}"
            break
        fi
    done
    for ((preset_k = 1; preset_k <= run_step_count; preset_k++)); do
        case "${run_step_kind[$preset_k]}" in
            code) pipeline_action="code" ;;
            review) pipeline_action="review" ;;
            maintainer) pipeline_action="maintain" ;;
            plan) pipeline_action="plan" ;;
        esac
        pipeline_fix_json=null
        if [[ "$preset_is_legacy_shaped" != true ]]; then
            pipeline_agent="${preset_step_agent[$preset_k]}"
            pipeline_harness="${preset_agent_harness[$pipeline_agent]}"
            pipeline_model_var="s${preset_k}_model"
            pipeline_model="${!pipeline_model_var}"
            pipeline_network="${preset_agent_network[$pipeline_agent]}"
            # pi-local is a permanent harness alias, not a harness of its
            # own -- every legacy seat expands it to "pi" plus a sealed
            # network before anything downstream compares harness names
            # (see the --harness/--review-harness/--maintainer-harness
            # blocks above). A composed step's preset_agent_harness/network
            # values come straight from the parser and skip that expansion,
            # so it has to happen here or this step's record disagrees with
            # the legacy convention for the identical seat.
            if [[ "$pipeline_harness" == "pi-local" ]]; then
                pipeline_harness="pi"
                pipeline_network="sealed"
            fi
            if [[ "${run_step_kind[$preset_k]}" != code \
                && "${run_step_kind[$preset_k]}" != plan \
                && "$preset_ro_multi" != true ]] \
                && { [[ "${preset_step_fix_default[$preset_k]:-}" != "1" ]] \
                    || [[ "${preset_step_fix_seat[$preset_k]:-}" != "$pipeline_first_code_agent" ]] \
                    || [[ "${preset_step_fix_repeat[$preset_k]:-1}" != "1" ]]; }; then
                pipeline_fix_model_var="s${preset_k}fix_model"
                pipeline_fix_harness="${preset_step_fix_harness[$preset_k]}"
                # The fix schema is harness/model/repeat only (decision 5) --
                # no network field to tell a sealed pi-local fix seat apart
                # from an OpenRouter pi one, the way the step object's own
                # "network" key does. Fold that distinction into the harness
                # name instead: fold harness pi + network sealed into the
                # same "pi-local" spelling a preset can write directly, and
                # leave a literal "pi-local" alone rather than collapsing it
                # into the ambiguous "pi".
                if [[ "$pipeline_fix_harness" == "pi" \
                    && "${preset_step_fix_network[$preset_k]}" == "sealed" ]]; then
                    pipeline_fix_harness="pi-local"
                fi
                pipeline_fix_json="$(jq -n \
                    --arg harness "$pipeline_fix_harness" \
                    --arg model "${!pipeline_fix_model_var}" \
                    --argjson repeat "${preset_step_fix_repeat[$preset_k]}" \
                    '{harness: $harness,
                      model: (if $model == "" then null else $model end),
                      repeat: $repeat}')"
            fi
        else
            case "${run_step_kind[$preset_k]}" in
                code)
                    pipeline_harness="$harness"
                    pipeline_model="$model"
                    pipeline_network="$network"
                    ;;
                review)
                    # Without --review-harness (and no preset reviewer
                    # agent, which would have set review_harness_given true
                    # and gone through the same fallback the CLI flag does
                    # at the harness-split blocks above), review_harness and
                    # review_network stay "" until long after this block
                    # runs: the leg actually runs on the implement harness
                    # and network (see review_sandbox_cmd's own
                    # "review_harness_given == true" branch below), so that
                    # is what pipeline.json must say too, not a bare "".
                    # The two cases are not one bare ":-" fallback apiece:
                    # once review_harness_given is true, review_network is a
                    # true fact about the NAMED seat ("" meaning genuinely
                    # not sealed), and must not inherit the implement seat's
                    # network just because it happens to be unset -- the
                    # same split fs_emit_prompt_preamble's setup already
                    # makes below, near review_preamble_network.
                    if [[ "$review_harness_given" == true ]]; then
                        pipeline_harness="$review_harness"
                        pipeline_model="$review_model"
                        pipeline_network="${review_network:-}"
                    else
                        pipeline_harness="$harness"
                        pipeline_model="${review_model:-$model}"
                        pipeline_network="$network"
                    fi
                    if [[ -n "$fix_harness" || "$fix_repeat" != "1" ]]; then
                        if [[ -n "$fix_harness" ]]; then
                            pipeline_fix_harness="$fix_harness"
                            pipeline_fix_model="$fix_model"
                            pipeline_fix_network="$fix_network"
                        else
                            pipeline_fix_harness="$harness"
                            pipeline_fix_model="$model"
                            pipeline_fix_network="$network"
                        fi
                        # Same fold as the composed branch above: the fix
                        # schema has no network field, so a sealed pi fix
                        # seat has to keep the "pi-local" spelling or it is
                        # byte-identical to an unsealed OpenRouter pi one.
                        if [[ "$pipeline_fix_harness" == "pi" \
                            && "$pipeline_fix_network" == "sealed" ]]; then
                            pipeline_fix_harness="pi-local"
                        fi
                        pipeline_fix_json="$(jq -n \
                            --arg harness "$pipeline_fix_harness" \
                            --arg model "$pipeline_fix_model" \
                            --argjson repeat "$fix_repeat" \
                            '{harness: $harness,
                              model: (if $model == "" then null else $model end),
                              repeat: $repeat}')"
                    fi
                    ;;
                maintainer)
                    # Same fallback split as the review step above, for the
                    # same reason: maintainer_harness/maintainer_network are
                    # only defaulted to the implement seat's own values once
                    # the maintainer loop actually compiles, hundreds of
                    # lines below this block. maintainer_model has no such
                    # split to make -- it is mandatory whenever
                    # maintainer_loop_cap != 0, so it is never the
                    # implement model in disguise.
                    if [[ "$maintainer_harness_given" == true ]]; then
                        pipeline_harness="$maintainer_harness"
                        pipeline_network="${maintainer_network:-}"
                    else
                        pipeline_harness="$harness"
                        pipeline_network="$network"
                    fi
                    pipeline_model="$maintainer_model"
                    if [[ -n "$mntfix_harness" || "$mntfix_repeat" != "1" ]]; then
                        if [[ -n "$mntfix_harness" ]]; then
                            pipeline_fix_harness="$mntfix_harness"
                            pipeline_fix_model="$mntfix_model"
                            pipeline_fix_network="$mntfix_network"
                        else
                            pipeline_fix_harness="$harness"
                            pipeline_fix_model="$model"
                            pipeline_fix_network="$network"
                        fi
                        # Same fold as the review step above.
                        if [[ "$pipeline_fix_harness" == "pi" \
                            && "$pipeline_fix_network" == "sealed" ]]; then
                            pipeline_fix_harness="pi-local"
                        fi
                        pipeline_fix_json="$(jq -n \
                            --arg harness "$pipeline_fix_harness" \
                            --arg model "$pipeline_fix_model" \
                            --argjson repeat "$mntfix_repeat" \
                            '{harness: $harness,
                              model: (if $model == "" then null else $model end),
                              repeat: $repeat}')"
                    fi
                    ;;
            esac
        fi
        pipeline_step_json="$(jq -n \
            --arg action "$pipeline_action" \
            --arg harness "$pipeline_harness" \
            --arg model "$pipeline_model" \
            --argjson repeat "${run_step_cap[$preset_k]}" \
            --arg network "$pipeline_network" \
            --argjson fix "$pipeline_fix_json" \
            '{action: $action, harness: $harness,
              model: (if $model == "" then null else $model end),
              repeat: $repeat,
              network: (if $network == "sealed" then "sealed" else null end),
              fix: $fix}')"
        pipeline_steps_json="$(jq --argjson step "$pipeline_step_json" \
            '. + [$step]' <<<"$pipeline_steps_json")"
    done
    jq -n --argjson steps "$pipeline_steps_json" '{steps: $steps}' \
        > "$pipeline_json_out"
    fi
}
fs_write_pipeline_json "$run_dir/pipeline.json"
# fs_lock_clone_dir lives in fork-sandbox-lib.sh, shared with the generated
# runner below, which reacquires the same lock as its own first action.

# clone_reused feeds the resumed-session continuation prompt below: a reused
# clone keeps the same absolute path and the same branch history across
# wakes, which makes several claims in that prompt's "stale paths" section
# false, so it is rewritten when this is true.
clone_reused=false
clone_lock_fd=""
if [[ "$k8s_runner_mode" == true ]]; then
    # No host clone: the host builds the run directory, the
    # pod executes it, and the pod's own clone lives at a pod-local path
    # this host process never creates, reads or writes -- the entrypoint's
    # RUN_DIR arm clones INTO it, pod-side, before run.sh starts. clone_dir
    # is still set, to the path the pod will use, because every later
    # stage (prompts, the preamble, fs_build_sandbox_cmd) composes text
    # that names it -- a pod run never resolves it against this host's
    # filesystem, only emits it as a string. pod_work_dir defaults to
    # /work, the entrypoint's own mount point, overridable (test-only, the
    # same class as FS_LEG_RETRY_DELAYS) so a test can drive the
    # entrypoint's RUN_DIR arm against a throwaway directory instead of
    # the real /work no test may write to.
    pod_work_dir="${FORK_SANDBOX_K8S_WORK_DIR:-/work}"
    clone_dir="$pod_work_dir/clone"
elif $no_repo; then
    # An empty, writable git repo stands in for the clone, so the consumers
    # that expect clone_dir/.git (session state, the stop guard, status) work
    # unchanged. One empty commit gives base_sha something to name. Nothing
    # is ever fetched back from it; it lives and dies with the run dir.
    # Built under its own name, not clone_dir: the host-side git below runs
    # before any sandbox has touched the directory, so it is safe, and the
    # pin in tests/fork-sandbox-uncommitted-test.sh (no host git against
    # "$clone_dir") stays meaningful for every later line.
    no_repo_work="$run_dir/work"
    mkdir -p "$no_repo_work"
    if ! git init --quiet "$no_repo_work" \
        || ! git -C "$no_repo_work" -c user.name=fork-sandbox \
            -c user.email=fork-sandbox@localhost -c commit.gpgsign=false \
            -c core.hooksPath=/dev/null \
            commit --quiet --allow-empty -m "fork-sandbox: empty work dir" \
        || ! base_sha="$(git -C "$no_repo_work" rev-parse HEAD)"; then
        echo "Error: could not create the empty work dir '$no_repo_work'." >&2
        rm -rf "$run_dir"
        exit 1
    fi
    clone_dir="$no_repo_work"
    # shellcheck disable=SC2034  # read by fs_emit_prompt_preamble in the lib
    FS_PREAMBLE_NO_REPO=true
    checkout_sha="$base_sha"
    return_base_sha="$base_sha"
elif [[ -z "$clone_dir_flag" ]]; then
    # Name the parent 'clone', not 'repo'. A directory called 'repo' sitting
    # one level above the checkout reads like the repository root, and a
    # session that builds an absolute path by hand drops the last segment and
    # reads nothing. The error it gets back says "No such file or directory",
    # which looks like a missing file rather than a wrong path.
    clone_dir="$run_dir/clone/$(basename "$origin_repo")"
    mkdir -p "$run_dir/clone"

    echo "Cloning '$origin_repo' for the sandbox..." >&2
    # Take the run dir back out if the clone fails, so a bad branch name does
    # not leave an empty directory behind under the scratch root.
    if ! fs_make_clone "$origin_repo" "$branch" "$clone_dir" \
        "${checkout_ref:+${checkout_sha:-$base_sha}}"; then
        rm -rf "$run_dir"
        exit 1
    fi
elif ! git -C "$clone_dir_flag" rev-parse --git-dir >/dev/null 2>&1; then
    if [[ -e "$clone_dir_flag" ]]; then
        echo "Error: --clone-dir '$clone_dir_flag' exists and is not a git" >&2
        echo "repository." >&2
        exit 1
    fi
    # First wake for this --clone-dir: used AS GIVEN, not nested under the
    # project's basename -- the caller named the exact directory it expects
    # the workspace at, and nesting here would silently change that path out
    # from under it.
    clone_dir="$clone_dir_flag"
    mkdir -p "$(dirname "$clone_dir")"

    echo "Cloning '$origin_repo' for the sandbox..." >&2
    # true: this is a NEW persistent workspace, so fs_make_clone dissociates
    # it from the origin's object store once created (see its own comment for
    # why a --shared clone that outlives this run is a corruption hazard).
    if ! fs_make_clone "$origin_repo" "$branch" "$clone_dir" \
        "${checkout_ref:+${checkout_sha:-$base_sha}}" true; then
        rm -rf "$clone_dir"
        exit 1
    fi
else
    # Reuse: lock the workspace BEFORE touching its git state at all. A
    # second run given a live seat's --clone-dir must find out it is locked
    # before it fetches or checks out a branch there -- taking the lock only
    # afterward (as a "belt and braces" afterthought, below) is too late: by
    # the time flock refuses, this run has already switched the live
    # holder's checked-out branch out from under it, and exiting now does
    # not undo that.
    clone_dir="$clone_dir_flag"
    clone_reused=true
    # shellcheck disable=SC2034  # read by fs_emit_prompt_preamble in the lib
    FS_PREAMBLE_CLONE_REUSED=true

    echo "Reusing '$clone_dir' for the sandbox..." >&2
    fs_lock_clone_dir "$clone_dir"

    # Fetch from the origin first, so upstream work done since the last
    # wake is visible, then start the new branch at the clone's own current
    # HEAD -- the previous wake's branch tip -- so this wake's commits build
    # on the last one's instead of an agent silently losing its own work
    # across wakes. Unlike fs_make_clone's fresh path, there is no "already
    # checked out at the right commit" default to fall back to silently: a
    # fresh clone sits at origin's HEAD the moment git clone finishes, but a
    # reused clone's own HEAD may be unresolvable (the empty-repo edge
    # case), so the fallback must be given explicitly rather than only when
    # --checkout was passed. checkout_sha is always resolved by this point
    # -- to the checked-out ref's sha when --checkout was given, to base_sha
    # otherwise. --checkout, when given, pins the start point instead of
    # the clone's own tip, exactly as a fresh clone would; fs_reuse_clone
    # prints back whichever sha it actually started the branch from, so the
    # run's commit accounting and loop guards can measure against what this
    # wake's branch really started at rather than against base_sha/
    # return_base_sha as resolved before reuse was known.
    if ! reuse_start_sha="$(fs_reuse_clone "$clone_dir" "$branch" "$checkout_ref" "$checkout_sha")"; then
        exit 1
    fi
    return_base_sha="$reuse_start_sha"
    # base_sha stays as computed above in review-only mode: --review-base
    # can name a review range base older than the checkout, deliberately
    # different from the commit the clone actually started from.
    [[ "$review_only" == true ]] || base_sha="$reuse_start_sha"

    # pi's session dir is a fixed path under this workspace's .git (see
    # out_pi_session_dir in fs_build_sandbox_cmd, below) so that it survives
    # the sandbox's ephemeral scratch $HOME -- but a fixed path is also the
    # SAME path every wake of this seat writes to. Left alone, wake 2 would write
    # beside wake 1's session files rather than replace them, and the cost
    # walk and last-stopReason check near the end of the runner sum and read
    # every file under a leg's directory: a fresh clone starts with none, so
    # a reused one is put at that same parity here, before anything below
    # can build a pi command that points at it.
    rm -rf "$clone_dir"/.git/pi-session*

    # claude-sandboxed rescues its transcript to claude-session/ in the work
    # dir -- the clone itself, not under .git -- on every leg that runs
    # without --session-state (every review, fix and maintainer leg; see
    # fs_build_sandbox_cmd). fs_make_clone already keeps it out of what a
    # leg's `git add -A` can commit, via .git/info/exclude, but nothing
    # removes the files themselves: left alone, a persistent seat's
    # workspace would keep every leg's transcript from every past wake
    # forever. A fresh clone starts with none, so a reused one is put at
    # that same parity here too.
    rm -rf "$clone_dir/claude-session"
fi
# Belt and braces on top of the postmaster's routing rule 4 (which already
# serializes wakes for one seat by refusing a second spawn while a run is
# live): a persistent --clone-dir workspace is now reused across wakes, so a
# second concurrent run in the same directory would corrupt its git state. A
# fresh clone under $run_dir carries no such risk -- it dies with this run
# and nothing else can ever reach it -- so the lock is only taken when a
# --clone-dir was given. The reuse branch above already took it, before
# doing any git work in that workspace; this covers the first-wake-for-this-
# --clone-dir branch, where the workspace did not exist until fs_make_clone
# just created it and so could not have raced anything. Held by THIS
# launcher process only for as long as the launcher itself is touching the
# workspace -- the fetch/checkout above, and the provisioning below -- and
# released just before the runner starts (see the release beside the
# generated run.sh, below). Without --foreground this process exits the
# moment `tmux new-session -d` returns, and a plain fd held here does not
# survive that: with a tmux server already running, the new session is a
# child of that unrelated, older server and never had the fd; with no
# server running, tmux forks one that inherits the fd and then holds it for
# the server's lifetime, wedging the seat long after this run ends. Either
# way the lock's holder has to be the runner process, not this one -- see
# clone_lock_path/clone_lock_fd in the runner below, which reacquires it as
# the runner's first action. See pm_lock_acquire in
# fork-sandbox-postmaster.sh for why this is flock rather than a pid file.
if [[ -n "$clone_dir_flag" && -z "$clone_lock_fd" ]]; then
    fs_lock_clone_dir "$clone_dir"
fi
# A cover-only retry starts at the reviewed head (--checkout) but measures
# against the held wake's original base: that is what FS_FINALIZE_BASE and
# finalize's "no commits above the base" read. The branch accounting
# (return_base_sha) moves with it, so a branch finalize left at the
# reviewed head still counts its reviewed commits and comes back, rather
# than being removed as a branch with nothing above its start; the cluster
# path fetches the branch back either way. cover_only_start keeps the
# start point for the runner's guard.
cover_only_start=""
if [[ -n "$cover_only_base" ]]; then
    cover_only_start="$return_base_sha"
    if ! (cd "$origin_repo" && git cat-file -e "$cover_only_base^{commit}" 2>/dev/null \
        && git merge-base --is-ancestor "$cover_only_base" "$cover_only_start"); then
        echo "Error: --cover-only '$cover_only_base' is not a commit in $origin_repo" >&2
        echo "that the checkout ($cover_only_start) descends from." >&2
        exit 1
    fi
    base_sha="$cover_only_base"
    return_base_sha="$cover_only_base"
fi
if [[ "$k8s_runner_mode" == true ]] || $no_repo; then
    # (A --no-repo run takes this arm too: no origin repo to read any of it
    # from.) None of this host-side machinery applies to a pod: there are no
    # alternates to collect (the pod never shares an object store with a
    # host clone), no node toolchain to provision (the image already
    # carries whatever the pod needs), and no per-run services (the
    # services hook is host-side code that never runs where the pod's
    # own clone lives). Every output these stages would have produced is
    # set to its own "did nothing" value directly, so every later reader
    # sees exactly what a local run with none of these features sees.
    FS_ALTERNATES=()
    FS_NODE_FLAGS=()
    FS_PROVISION_RO_FLAGS=()
    services_enabled=0
    provision_enabled=0
    services_hook_dir=""
    services_script=""
    sockets_dir=""
    services_project=""
else
fs_collect_alternates "$clone_dir"

# Node toolchain and dependencies, for a repo that has them (fs_node_provision
# in the lib explains both halves).
fs_node_provision "$origin_repo" "$clone_dir" "$clone_reused"

# Per-run services and provision-ro binds, for a repo that opts in with
# .agents/sandbox-services/ (or the legacy .claude/sandbox-services/). Both are
# host-side or origin-reading actions
# driven by committed config, so they run only when that config is trusted:
# not with --no-services, and — when a trust ref is named, as a review of an
# untrusted pull request head does — only if the checked-out ref did not
# change the hook relative to that ref.
services_enabled=0        # docker compose services are stood up
provision_enabled=0       # provision-ro binds are honored
provision_list_dir=""     # where the provision-ro list is read from; empty = the clone's
services_hook_dir="$(fs_services_dir "$clone_dir")"
if ! $no_services && [[ -d "$services_hook_dir" ]]; then
    services_trusted=1
    if [[ -n "$checkout_ref" && -z "$services_trust_ref" ]]; then
        # --checkout names an arbitrary ref, which may be untrusted — a fetched
        # pull-request head, say. A services hook is host-side code, and this
        # script is blanket-approved, so the boundary is here, not a prompt: a
        # checked-out ref does not get its hook run without a trust anchor.
        #
        # provision-ro is a separate decision: its list is read from the clone,
        # i.e. the ref's own copy, which could name the origin's .env. So the
        # list comes from the ORIGIN checkout's own contract instead — the
        # same list a plain run from that checkout would use.
        echo "Warning: --checkout names an unanchored ref, so its per-run" >&2
        echo "services hook is NOT run — a hook is host-side code and the ref" >&2
        echo "may be untrusted. Pass --services-trust-ref <trusted-base> to" >&2
        echo "enable it, or --no-services to skip this quietly. provision-ro" >&2
        echo "binds still apply, from the origin checkout's own list, not the" >&2
        echo "ref's." >&2
        services_trusted=0
        provision_enabled=1
        provision_list_dir="$(fs_services_dir "$origin_repo")"
    elif [[ -n "$services_trust_ref" ]]; then
        # Run git in the ORIGIN, never the clone: the clone's git config is
        # writable by the sandbox. Three-dot, so only what the checked-out ref
        # changed relative to the trust ref counts — a hook change made on the
        # base branch that the ref never touched does not disable it.
        # git diff --quiet exits 0 for unchanged, 1 for changed, and higher
        # when it could not evaluate the refs at all. Only 1 means what the
        # warning says. A bad ref must be loud instead: the caller named an
        # anchor on purpose, and a typo silently disabling services would
        # change the run while blaming the checked-out ref for it.
        trust_diff_rc=0
        # Diff BOTH contract paths, not only the resolved one: a hostile ref
        # could ADD a hook at the path the base lacks, and that must count as a
        # change. .agents/sandbox-services/ is current, .claude/ the fallback.
        (cd "$origin_repo" && git diff --quiet \
            "${services_trust_ref}...${checkout_sha}" \
            -- .agents/sandbox-services/ .claude/sandbox-services/) || trust_diff_rc=$?
        if (( trust_diff_rc == 1 )); then
            echo "Warning: the checked-out ref changes the sandbox-services" >&2
            echo "contract (.agents/ or .claude/sandbox-services/) relative to the" >&2
            echo "trusted base, so per-run services and" >&2
            echo "provisioning are disabled for this run. A services hook is" >&2
            echo "host-side code; a modified one from an untrusted ref is not run." >&2
            services_trusted=0
        elif (( trust_diff_rc != 0 )); then
            echo "Error: git could not evaluate --services-trust-ref" >&2
            echo "'$services_trust_ref' against '$checkout_sha' (git exited" >&2
            echo "$trust_diff_rc; its error is above). Fix the ref — is it" >&2
            echo "fetched? — and rerun." >&2
            exit 1
        fi
    fi
    # Everything above judges committed refs. A reused --clone-dir is the
    # previous wake's sandbox output, so its contract must also match a
    # trusted commit file for file (fs_reused_services_trusted).
    if (( services_trusted )) && [[ "$clone_reused" == true ]] \
        && ! fs_reused_services_trusted "$origin_repo" \
            "${services_trust_ref:-$(git -C "$origin_repo" rev-parse HEAD)}" \
            "$reuse_start_sha" "$clone_dir"; then
        echo "Warning: this reused --clone-dir's sandbox-services contract" >&2
        echo "(.agents/ or .claude/sandbox-services/) does not match a trusted" >&2
        echo "commit -- an earlier wake changed it, committed or not -- so" >&2
        echo "per-run services and provisioning are disabled for this run." >&2
        services_trusted=0
    fi
    if (( services_trusted )); then
        provision_enabled=1
        if [[ -f "$services_hook_dir/sandbox-services.sh" ]]; then
            if command -v docker >/dev/null; then
                services_enabled=1
            else
                echo "Warning: the sandbox-services contract is present but docker" >&2
                echo "is not on PATH; running without per-run services." >&2
            fi
        fi
    fi
elif ! $no_services && [[ -n "$checkout_ref" && -z "$services_trust_ref" ]]; then
    # An unanchored ref that carries no contract directory of its own: there
    # is no hook to distrust, but the origin's own provision-ro list still
    # applies, exactly as in the branch above.
    provision_enabled=1
    provision_list_dir="$(fs_services_dir "$origin_repo")"
fi

# Provision-ro binds (read-only origin paths into the clone). Gated by the trust
# decision above, but not the same one as the services: an unanchored
# --checkout keeps services off while reading the list from the origin.
# fs_provision_ro fills FS_PROVISION_RO_FLAGS.
if (( provision_enabled )); then
    fs_provision_ro "$origin_repo" "$clone_dir" "$provision_list_dir"
fi

# A services compose must pull its images, never build them: a `build:` runs
# Dockerfile steps from the checked-out clone on the HOST daemon, with
# unrestricted network — content the trust check above does not cover, since it
# diffs only the sandbox-services dir and a hostile ref can edit a Dockerfile
# alone. Refuse the mechanism rather than run it. The clone is still trusted
# committed state at this point (the sandbox has not started, and a reused
# clone's contract was just matched against a trusted commit), so checking it
# here equals checking the copy taken below.
#
# This scans the hook dir only. A repo using the overlay variant keeps its base
# compose at the repo root, and may name a repo-root overlay too (referenced
# from its own hook script); both are outside this scan, exactly as the base
# compose always was. The protection there is the trusted, trust-diffed hook not
# invoking a build — not this grep.
if (( services_enabled )); then
    if grep -rqE '^[[:space:]]*build[[:space:]]*:' "$services_hook_dir" \
        --include='*.yml' --include='*.yaml' 2>/dev/null; then
        echo "Warning: the services compose contains a 'build:' key, so per-run" >&2
        echo "services are disabled for this run. Images must be pulled, never" >&2
        echo "built: a build runs Dockerfile steps from the checked-out clone on" >&2
        echo "the host, outside the sandbox and outside the trust check. See the" >&2
        echo "contract in skills/fork-sandbox/SKILL.md." >&2
        services_enabled=0
    fi
fi

# Stand the services up: create the sockets directory, copy the hook out of the
# clone before the sandbox can touch it, and name a compose project the orphan
# sweep can recognize. The copy matters — the clone is trusted committed state
# now but becomes untrusted the moment the sandbox writes to it, and `down`
# runs after that. The run dir is never bound into the sandbox, so a copy here
# stays trusted for both up and down.
services_script=""
sockets_dir=""
services_project=""
if (( services_enabled )); then
    sockets_dir="$run_dir/services/sockets"
    mkdir -p "$sockets_dir"
    cp -a "$services_hook_dir" "$run_dir/services/hook"
    services_script="$run_dir/services/hook/sandbox-services.sh"
    chmod +x "$services_script" 2>/dev/null || true
    # Compose project names must be lowercase alphanumeric and hyphens. The run
    # dir basename already begins 'claude-fork-sandbox', which is the
    # distinctive prefix the orphan sweep matches on. Do NOT prepend another
    # 'claude-': a broad 'claude-*' sweep would also match unrelated user
    # compose projects (any `docker compose` run in a 'claude-*' directory) and
    # delete their volumes.
    services_rd_base="$(basename "$run_dir")"
    services_project="${services_rd_base,,}"
    services_project="${services_project//[^a-z0-9-]/-}"
    # Case-folding collapses mktemp's case-sensitive uniqueness, so two
    # concurrent runs could fold to one project name — and one run's `down -v`
    # would then destroy the other's volumes mid-session. A checksum of the
    # original basename keeps folded names distinct. The orphan sweep in the
    # generated runner derives live names the same way; keep the two matched.
    services_project="$services_project-$(printf '%s' "$services_rd_base" | cksum | cut -d' ' -f1)"
    fs_reject_unsafe_chars "$sockets_dir" "$services_script" "$services_project"
fi
fi
if (( ${#services_env[@]} )) && (( ! services_enabled )); then
    echo "Warning: --services-env is ignored: this run starts no per-run" >&2
    echo "services, so there is no hook to pass it to." >&2
fi

# The self-review skills and the read-only script toolbox, so an unattended
# session can end its work the way an interactive one does: run
# commit-then-review, which drives review-context.sh. Two skills go in.
# commit-then-review is the wrapper. code-review-portable is the review engine
# itself, a harness-agnostic stand-in for the built-in /code-review — which is
# compiled into claude and so exists on no other harness; a handoff for pi,
# pi-local or codex asks for it by name, while claude keeps its built-in. The
# skills are instructions; the scripts are whatever your toolbox holds, and any
# that want a credential fail closed in the sandbox, because the ones they reach
# for — a forge token, gh, slack — are not in the environment. Keep secrets out
# of that directory: it is bound read-only into every run. A pi run does carry
# one key, its own OpenRouter key, and no script here uses that.
# The global CLAUDE.md stays out on purpose — a sandboxed run gets the
# project's CLAUDE.md from its own clone.
#
# Every harness gets the binds. pi implements the Agent Skills standard and its
# own documentation names ~/.claude/skills as a source, so the same directory
# serves both; the difference is that claude discovers a skill and pi has to be
# handed it with --skill, because the sandbox gives it a fresh $HOME with no
# settings file to read.
# Both destinations sit INSIDE $HOME/.claude, which claude-sandboxed also
# remaps wholesale to its per-run state dir. That works only because a backend
# applies binds shallowest destination first, so the remap goes down before the
# kit lands in it -- see the mount-order section of docs/sandbox-backend.md,
# and tests/sandbox-backend-bind-order-test.sh, which holds both backends to
# it. Ordered the other way the remap covers the kit and the run comes up
# without it: no error, no missing file, just a --review-loop whose review leg
# has no method and a --prepend-path aimed at nothing. Keep new binds under
# $HOME/.claude aware of that.
review_kit_flags=()
# Where code-review-portable ends up bound, for the review leg's prompt to
# point at. The bind puts it at the same absolute path inside the sandbox, so
# the path recorded here is the one the leg reads.
review_skill_dir=""
# A pod has no bwrap bind to put the skill at its host path -- it copies
# whichever absolute path it actually has: $run_dir, mounted into the
# agent container at that same host path (RUN_DIR). review_kit_flags
# stays empty (there is no bind to add); the legacy pod review loop's own
# ConfigMap-staged copy of this skill, gated on --review-loop, which a
# composed preset never passes, is untouched and not reused here.
if [[ "$k8s_runner_mode" == true ]]; then
    k8s_review_skill_src="$HOME/.claude/skills/code-review-portable"
    if [[ -d "$k8s_review_skill_src" ]]; then
        fs_reject_unsafe_chars "$k8s_review_skill_src"
        mkdir -p "$run_dir/skills"
        cp -a "$k8s_review_skill_src" "$run_dir/skills/code-review-portable"
        review_skill_dir="$run_dir/skills/code-review-portable"
    fi
else
for skill_name in commit-then-review code-review-portable; do
    skill_dir="$HOME/.claude/skills/$skill_name"
    [[ -d "$skill_dir" ]] || continue
    fs_reject_unsafe_chars "$skill_dir"
    review_kit_flags+=(--bind-ro "$skill_dir")
    [[ "$skill_name" == "code-review-portable" ]] && review_skill_dir="$skill_dir"
    # Written into "impl_harness_cmd" (and "rev_harness_cmd", when
    # --review-harness names its own pi/pi-local) directly -- the arrays
    # fs_resolve_harness left behind for each -- not a bare "harness_cmd":
    # fs_build_sandbox_cmd reads the prefixed array, and there is no bare
    # one to read any more. Checked independently per harness, since an
    # implement/review pair can mix a pi-family harness with one that
    # isn't: a pi-local implement reviewed by claude needs the skill flag
    # on its own leg but not the other's, and the reverse just as much.
    if [[ "$harness" == "pi" || "$harness" == "pi-local" ]]; then
        impl_harness_cmd+=(--skill "$skill_dir")
    fi
    if [[ "$review_harness_given" == true \
        && ( "$review_harness" == "pi" || "$review_harness" == "pi-local" ) ]]; then
        rev_harness_cmd+=(--skill "$skill_dir")
    fi
done
fi
# The agent kit rides in the same array, so it lands under $HOME/.claude/skills
# by the same shallowest-first bind order the comment above describes. Every
# seat gets the bind. A pi-family leg is also handed --skill, on every leg that
# runs pi -- implement, review, maintain and both fix seats -- not only the
# review legs the review kit is for. A seat that has no command of its own
# (review, maintain and fix legs fall back to the implement command) already
# has it from the implement leg.
for skill_dir in "${agent_kit_dirs[@]}"; do
    review_kit_flags+=(--bind-ro "$skill_dir")
    if [[ "$harness" == "pi" || "$harness" == "pi-local" ]]; then
        impl_harness_cmd+=(--skill "$skill_dir")
    fi
    if [[ "$review_harness_given" == true \
        && ( "$review_harness" == "pi" || "$review_harness" == "pi-local" ) ]]; then
        rev_harness_cmd+=(--skill "$skill_dir")
    fi
    if [[ "$maintainer_harness_given" == true \
        && ( "$maintainer_harness" == "pi" || "$maintainer_harness" == "pi-local" ) ]]; then
        mnt_harness_cmd+=(--skill "$skill_dir")
    fi
    if [[ "$fix_harness" == "pi" || "$fix_harness" == "pi-local" ]]; then
        fxr_harness_cmd+=(--skill "$skill_dir")
    fi
    if [[ "$mntfix_harness" == "pi" || "$mntfix_harness" == "pi-local" ]]; then
        fxm_harness_cmd+=(--skill "$skill_dir")
    fi
done
if [[ -d "$HOME/.claude/scripts" ]]; then
    review_kit_flags+=(--bind-ro "$HOME/.claude/scripts"
                       --prepend-path "$HOME/.claude/scripts")
    # The farm is per-file symlinks into checkouts (install.sh's doing), so
    # binding the farm alone mounts dangling links. It is also shared: other
    # projects link their own scripts into the same directory, and on a
    # machine with more than one checkout linked in, picking a single
    # directory -- whether "whichever link readdir returns first" or "this
    # script's own directory" -- drops every other checkout's links, and the
    # script a skill actually names (review-context.sh, for
    # commit-then-review) can easily be one of the dropped ones. There is no
    # way to know from here which checkout a skill will reach for, so bind
    # all of them: resolve every symlink in the farm to its target
    # directory, dedup, and bind each one. This script's own directory is
    # included even when the farm holds no links to it (or none at all),
    # since it is always a checkout whose scripts may be needed.
    declare -A _fs_farm_target_dirs=()
    _fs_farm_target_dirs["$script_dir"]=1
    while IFS= read -r -d '' _fs_farm_link; do
        _fs_farm_target_dir="$(dirname "$(readlink -f "$_fs_farm_link")")"
        [[ -d "$_fs_farm_target_dir" ]] && _fs_farm_target_dirs["$_fs_farm_target_dir"]=1
    done < <(find "$HOME/.claude/scripts" -maxdepth 1 -type l -print0)
    for _fs_farm_target_dir in "${!_fs_farm_target_dirs[@]}"; do
        [[ "$_fs_farm_target_dir" != "$HOME/.claude/scripts" ]] || continue
        if [[ -n "$scripts_snapshot" && "$_fs_farm_target_dir" == "$script_dir" ]]; then
            # THIS checkout's scripts are served from the run's snapshot, at
            # the checkout's own path, so the farm's symlinks into it resolve
            # to the launch-time copy and a checkout that moves mid-run
            # changes nothing in here. Other checkouts stay live.
            review_kit_flags+=(--bind-ro-at "$scripts_snapshot" "$script_dir")
        else
            review_kit_flags+=(--bind-ro "$_fs_farm_target_dir")
        fi
    done
    unset _fs_farm_target_dirs _fs_farm_target_dir _fs_farm_link
fi

# The operator inbox: the one channel that reaches a run after it has started.
# The host writes files into it with fork-sandbox-say.sh; the sandbox sees it
# read-only, and a read-only bind reflects host writes live, so an addendum
# written a minute from now is visible inside without remounting anything.
#
# This adds NO writable surface. The bind is read-only, and the run dir already
# lives under /var/tmp/claude-scratch/forks/, which is the same constraint
# --context-ro enforces on the one caller-chosen bind — so it is a path this
# script may legally mount.
#
# A function, like fs_compile_run_steps/fs_write_pipeline_json above, so a
# --k8s pod run stages its own inbox through the same code a local run
# uses. Reads run_dir/script_dir/harness/review_harness/maintainer_harness/
# fix_harness/mntfix_harness; writes the inbox_dir/inbox_hook/
# inbox_settings/inbox_settings_ro globals every caller below reads.
fs_stage_inbox() {
inbox_dir="$run_dir/inbox"
mkdir -p "$inbox_dir"
chmod 755 "$inbox_dir"
fs_reject_unsafe_chars "$inbox_dir"

# Delivery on the claude harness is by hook, so the session needs no
# cooperation: a PostToolUse hook puts an unread addendum next to the very next
# tool result, and a Stop hook refuses to let the session finish while one is
# unread. Both the hook script and the settings file naming it must be readable
# INSIDE the sandbox, and the run dir is not bound — only the inbox is. So both
# go in the inbox, as dotfiles: the hook and fork-sandbox-say.sh both work in
# '*.md', so a leading dot is invisible to them, and it keeps the sandbox's
# bind list at one entry instead of three. Nothing inside can rewrite them —
# the bind is read-only. Outside writers are now two, not one:
# fork-sandbox-say.sh, which only ever generates a '<epoch>-<nn>.md' addendum
# name, and fork-sandbox-postmaster.sh's pm_deliver_live, which writes
# 'mail-banner-<nnn>-<shortid>.md' and 'mail-thread-<nnn>-<shortid>.txt' into
# a live run's own inbox for its hook to surface as mail, not as an addendum
# — see fs_archive_inbox's own comment on why the two are kept apart.
inbox_hook=""
inbox_settings=""
inbox_settings_ro=""
# One hook and one settings file cover every claude leg this run has, not
# just the implement one: --review-harness claude (with a non-claude
# implement harness) still starts a claude session for its review leg, and
# --maintainer-harness claude does the same for its legs, and each needs the
# same delivery mechanism the implement leg would have gotten.
# fs_build_sandbox_cmd only wires --settings/--include-hook-events
# into a build whose OWN harness is claude, so creating these unconditionally
# whenever any leg's harness is claude, rather than only the implement one,
# is what makes a claude review or maintainer leg (implement pi, say)
# receive addenda at all instead of running the "no hook" harness it
# happens not to be. The maintainer is load-bearing here, not just for
# delivery: fs_archive_inbox below trusts the Stop hook's "cannot end with
# an addendum unread" guarantee for every leg whose harness is claude, so
# a claude maintainer leg with no hook installed would be archived as if
# it had delivered an addendum the session never saw.
#
# A composed --k8s run's five scalars above all name the phantom "impl"
# seat ($harness is forced to "pi" for any --k8s run with no --harness,
# which a composed preset never gives), so none of them see a real
# composed claude seat -- composed_has_claude_seat (computed in the k8s
# block above, over every real step and fix seat) is what has_claude_leg
# below already uses for the identical reason.
if [[ "$harness" == "claude" || "$review_harness" == "claude" \
    || "$maintainer_harness" == "claude" || "$fix_harness" == "claude" \
    || "$mntfix_harness" == "claude" \
    || ( "$k8s_runner_mode" == true && "$composed_has_claude_seat" == true ) ]]; then
    inbox_hook_src="${scripts_snapshot:-$script_dir}/fork-sandbox-inbox-hook.sh"
    if [[ ! -r "$inbox_hook_src" ]]; then
        echo "Error: $inbox_hook_src is missing. It delivers operator addenda" >&2
        echo "to a running session. Run install.sh in the fork-sandbox repo." >&2
        exit 1
    fi
    inbox_hook="$inbox_dir/.inbox-hook.sh"
    inbox_settings="$inbox_dir/.settings.json"
    inbox_settings_ro="$inbox_dir/.settings-readonly.json"
    install -m 755 "$inbox_hook_src" "$inbox_hook"

    # The commit guard: a second Stop hook, registered only in the EDITING
    # settings file, that refuses to let a leg finish with uncommitted work
    # in its clone -- see fork-sandbox-stop-guard.sh's header.
    stop_guard_hook_src="${scripts_snapshot:-$script_dir}/fork-sandbox-stop-guard.sh"
    if [[ ! -r "$stop_guard_hook_src" ]]; then
        echo "Error: $stop_guard_hook_src is missing. It stops a claude leg" >&2
        echo "from ending its turn with uncommitted work. Run install.sh in" >&2
        echo "the fork-sandbox repo." >&2
        exit 1
    fi
    stop_guard_hook="$inbox_dir/.stop-guard.sh"
    install -m 755 "$stop_guard_hook_src" "$stop_guard_hook"
    # Staged in the inbox: the run dir is never bound into the sandbox.
    stop_guard_config="$inbox_dir/.stop-guard-config"
    # An empty CLONE_DIR skips the check: a no-repo run's work dir is never
    # fetched back, so there is nothing to demand a commit for.
    if $no_repo; then
        printf 'CLONE_DIR=\n' > "$stop_guard_config"
    else
        printf 'CLONE_DIR=%s\n' "$clone_dir" > "$stop_guard_config"
    fi
    fs_reject_unsafe_chars "$stop_guard_hook" "$stop_guard_config"

    # jq builds it so the path is escaped properly rather than interpolated
    # into hand-written JSON. Stop takes no matcher; PostToolUse matches every
    # tool, because an addendum is not about any particular one.
    #
    # env: the Bash timeout cap is raised so a long suite can run in the
    # foreground without tripping it. Mirrored in
    # fork-sandbox-k8s-entrypoint.sh.
    #
    # Two settings files, differing only in the commit guard: a read-only leg
    # (review, maintainer, plan) gets .settings-readonly.json, since the
    # guard would trap it waiting for a commit it must never make.
    # fs_leg_settings_for_prefix picks between them.
    jq -n --arg hook "$inbox_hook" --arg guard "$stop_guard_hook" '{
        env: {
            BASH_MAX_TIMEOUT_MS: "3600000",
        },
        hooks: {
            PostToolUse: [ { matcher: "*",
                             hooks: [ { type: "command", command: $hook, timeout: 20 } ] } ],
            Stop: [ { hooks: [ { type: "command", command: $hook, timeout: 20 },
                               { type: "command", command: $guard, timeout: 30 } ] } ],
        },
    }' > "$inbox_settings"
    jq -n --arg hook "$inbox_hook" '{
        env: {
            BASH_MAX_TIMEOUT_MS: "3600000",
        },
        hooks: {
            PostToolUse: [ { matcher: "*",
                             hooks: [ { type: "command", command: $hook, timeout: 20 } ] } ],
            Stop: [ { hooks: [ { type: "command", command: $hook, timeout: 20 } ] } ],
        },
    }' > "$inbox_settings_ro"
    fs_reject_unsafe_chars "$inbox_hook" "$inbox_settings" "$inbox_settings_ro"
fi
}
fs_stage_inbox

# The artifact outbox: the ONE writable path outside the clone, bound
# --bind-rw beside the read-only inbox. This adds a writable surface, unlike
# everything above, and that is deliberate rather than an oversight -- an
# agent needs somewhere to put a screenshot, a report, a generated image, or
# (when --refresh-at is enabled) a hand-off nobody proactively reads out of
# the clone for it. It stays safe because it is read the same way the
# workspace and PLAN.md already are: the host only ever reads a hand-off as
# TEXT, and treats it as untrusted prompt content, never as anything to
# execute -- see the continuation prompt this script builds further down.
# Created and bound on every run, whether or not refresh is enabled.
if [[ "$k8s_runner_mode" == true ]]; then
    # Same reasoning as clone_dir above: a pod-local path this host
    # process names but never creates -- the entrypoint's own mkdir, pod-
    # side, is what actually makes it exist.
    outbox_dir="$pod_work_dir/outbox"
else
    outbox_dir="$run_dir/outbox"
    mkdir -p "$outbox_dir"
    chmod 755 "$outbox_dir"
fi
# The reply's place, as the leg sees it (the pod's path on --k8s).
[[ "$wake_reply" == true ]] && wake_reply_outbox="$outbox_dir"
fs_reject_unsafe_chars "$outbox_dir"

# A codex home cooling down after a codex usage-limit failure is never
# refused (one login per profile, no balancer): one warning line, once per
# run however many codex seats it has. A pod run's warning comes from
# fork-sandbox-k8s.sh submit instead.
if [[ -n "${codex_auth_src:-}" && "${k8s_runner_mode:-false}" != true ]]; then
    fs_codex_cooldown_warn "$(dirname -- "$codex_auth_src")"
fi

# Codex writes account quota snapshots only to its private rollout logs; its
# --json stdout carries token counts but omits rate limits. Preserve the
# narrow sessions subtree for the host-side run-end archival reader, which
# retains rate-limit snapshots in ~/.claude/codex-quota after this run
# directory is deleted. Never bind the user's real ~/.codex: it also holds
# the credential and unrelated interactive history.
codex_sessions_dir=""
# A composed pipeline's per-step and per-fix-seat harnesses never land in
# any of the five fixed scalars above -- preset_agent_harness/preset_step_
# fix_harness are the only place they live -- so a composed run whose only
# codex seat is, say, a step-3 review agent would otherwise leave this
# unset and later bind an empty path (see fs_build_sandbox_cmd's codex arm)
# into that step's sandbox command. Both arrays are declared empty (never
# unset) whether or not a preset is in play, so adding them here costs a
# legacy/no-preset run nothing.
for leg_harness in "$harness" "$review_harness" "$maintainer_harness" \
                   "$fix_harness" "$mntfix_harness" \
                   "${preset_agent_harness[@]}" "${preset_step_fix_harness[@]}"; do
    if [[ "$leg_harness" == codex ]]; then
        codex_sessions_dir="$run_dir/codex-sessions"
        mkdir -p "$codex_sessions_dir"
        chmod 700 "$codex_sessions_dir"
        fs_reject_unsafe_chars "$codex_sessions_dir"
        break
    fi
done
unset leg_harness

refresh_config=""
if (( refresh_enabled )); then
    # The hook's own settings, in the same inbox-dotfile trick .settings.json
    # uses above: the run dir itself is never bound, so anything the hook
    # needs to read has to live somewhere that IS. THRESHOLD_TOKENS is
    # resolved on the host, from --refresh-at and the model's context window,
    # so the hook does no fraction math; OUTBOX_DIR is this same directory,
    # named so the hook can check it without knowing the run dir layout.
    refresh_config="$inbox_dir/.refresh-config"
    {
        printf 'THRESHOLD_TOKENS=%s\n' "$refresh_threshold_tokens"
        printf 'OUTBOX_DIR=%s\n' "$outbox_dir"
        # CLONE_DIR: the clone is bound into the sandbox at this same
        # absolute path (see fs_build_sandbox_cmd below), so the hook can
        # stat $CLONE_DIR/.git/logs/HEAD without knowing anything else about
        # the run's layout -- see its own comment on why the reflog and not
        # the index.
        printf 'CLONE_DIR=%s\n' "$clone_dir"
        # CEILING_TOKENS: floor(0.8 * the model's context window), resolved
        # alongside THRESHOLD_TOKENS by fs_refresh_resolve. The hook uses it
        # to give each leg its own working budget from where IT started,
        # rather than always nudging at the same absolute THRESHOLD_TOKENS
        # -- see the hook's own comment on the formula.
        printf 'CEILING_TOKENS=%s\n' "$refresh_ceiling_tokens"
    } > "$refresh_config"
    fs_reject_unsafe_chars "$refresh_config"
fi

# The handoff is the whole prompt, so prepend the one fact the caller cannot
# know: where the clone ended up. The session starts there, so relative paths
# always work — but a model that writes an absolute path by hand can drop a
# segment, and the "No such file or directory" it gets back reads as a missing
# file rather than a wrong path. Naming the directory once, at the top, costs
# nothing and removes the guess.
handoff_copy="$run_dir/handoff.md"

# A verbatim snapshot of the caller's own handoff, no preamble and no
# overlay, taken now rather than re-read from $handoff_file later: this run's
# --refresh-at continuations (below) embed it as the authoritative brief, and
# the launching session may edit $handoff_file after this run starts. Taking
# the copy here means a continuation always sees what leg 1 saw. Only
# refresh_build_prompt reads this back, and only a refresh-enabled run ever
# calls it, so the snapshot itself is skipped otherwise -- see SKILL.md's
# "--refresh-at only" note on this file.
handoff_original="$run_dir/handoff-original.md"
brief_warning=""
if (( refresh_enabled )); then
    fs_reject_unsafe_chars "$handoff_original"
    cat -- "$handoff_file" > "$handoff_original.part"
    mv -- "$handoff_original.part" "$handoff_original"
    # Advisory only: a brief that is already a large share of a leg's own
    # working budget is the single biggest cause of a chain that nudges
    # repeatedly and commits nothing -- see fs_refresh_warn_brief's own
    # comment. Printed here, at launch, so it is seen before any leg runs;
    # the text is kept in brief_warning and appended to sandbox.log once
    # that file is created (it is truncated, so nothing written earlier
    # would survive), so it also lands in the run's own record.
    brief_warning="$(fs_refresh_warn_brief "$handoff_original" "$refresh_threshold_tokens")"
    if [[ -n "$brief_warning" ]]; then
        printf '%s\n' "$brief_warning" >&2
    fi
fi

# fs_emit_prompt_preamble (fork-sandbox-lib.sh) takes its network argument
# explicitly rather than reading $harness itself, so it can also serve
# fork-sandbox-k8s.sh's pod, which is a network situation of its own. Each
# leg carries its own network value already (set alongside its harness);
# resolve the preamble's copy of it here: "sealed" when that leg's network
# is sealed (no network at all), empty for pinned (unrestricted).
preamble_network=""
[[ "$network" == "sealed" ]] && preamble_network=sealed

# A function, like fs_compile_run_steps/fs_write_pipeline_json/
# fs_stage_inbox above: every per-leg prompt this launcher renders, local or
# --k8s pod, goes through this one copy. $1 is prompt_inbox_write, passed as
# fs_emit_prompt_preamble's own inbox_write argument at every call site
# below -- "" locally (today's text) or "pod" for a --k8s pod run, so the
# addendum-delivery wording matches which process actually watches the
# inbox. Reads run_dir/clone_dir/inbox_dir/outbox_dir/outbox_max_bytes/
# plan_file/branch/base_sha/review_skill_dir/handoff_file/review_loop_cap/
# maintainer_loop_cap/review_only/harness and seat state resolved above;
# writes review_prompt/fix_prompt_header/the per-kind verdict files/
# maintainer_prompt/run_step_prompt[]/continuation_prompt_header and every
# composed seat's own s<K>.../s<K>fix_prompt_header globals.
fs_render_leg_prompts() {
    local prompt_inbox_write="$1"
# The review leg's own preamble, separate from the implement/fix one above:
# fs_emit_prompt_preamble's $harness argument decides whether the prompt
# describes claude's automatic addendum push or the "you have to look"
# instructions every other harness gets, and $network decides whether it
# describes a sealed sandbox -- both are true facts about whichever harness
# is ABOUT TO RUN that leg, not necessarily the implement harness. A fix
# leg stays on the implement harness unless a preset seats its own fix
# agent, so the default fix header below keeps reading
# $harness/$preamble_network directly and a preset fix seat gets a header
# of its own.
review_preamble_harness="$harness"
review_preamble_network="$preamble_network"
if [[ "$review_harness_given" == true ]]; then
    review_preamble_harness="$review_harness"
    review_preamble_network=""
    [[ "${review_network:-}" == "sealed" ]] && review_preamble_network=sealed
fi

# The preset fix seats' preambles, same rule: describe the harness that is
# about to run the leg.
fxr_preamble_network=""
if [[ -n "$fix_harness" ]]; then
    [[ "${fix_network:-}" == "sealed" ]] && fxr_preamble_network=sealed
fi
fxm_preamble_network=""
if [[ -n "$mntfix_harness" ]]; then
    [[ "${mntfix_network:-}" == "sealed" ]] && fxm_preamble_network=sealed
fi

# The maintainer leg's own preamble follows the review leg's: it describes
# whichever harness is ABOUT TO RUN that leg. Without --maintainer-harness
# the default is the implement harness -- set here, once, so the prompt,
# the runner, run.env and the summary all read a concrete
# maintainer_harness/maintainer_network rather than branching on
# maintainer_harness_given at every use site.
#
# This read of maintainer_loop_cap (and every other one below it in this
# launcher) survives the cap-scalar retirement on purpose: it is not a "does
# this run have a maintainer step" gate that a run_step_kind scan could
# replace, it decides whether to build the fixed-name legacy maintainer seat
# (maintainer_harness/maintainer_sandbox_cmd/maintainer-prompt.md/...) that
# only a legacy-shaped run's fixed maintainer step reads. A composed
# maintainer step is seated by its own "s<K>_*" values instead and must
# never touch these fixed names or their files -- composed output stays
# byte-for-byte as today (handoff, "Out of scope"). Converting this to a
# bare run_step_kind == maintainer scan would fire for a composed maintainer
# step too and build maintainer-prompt.md for it, which is the regression
# the byte-for-byte constraint forbids. review_loop_cap/maintainer_loop_cap
# are refused outright for any composed preset (see the "cannot be combined
# with preset" checks above, near preset_is_legacy_shaped), so a bare
# "> 0" read of either is already exactly "legacy-shaped and this tier is
# on" -- the guard a scan would have to spell out longer, not a stray global.
maintainer_preamble_harness="$harness"
maintainer_preamble_network="$preamble_network"
if (( maintainer_loop_cap > 0 )); then
    if [[ "$maintainer_harness_given" != true ]]; then
        maintainer_harness="$harness"
        maintainer_network="$network"
    else
        maintainer_preamble_harness="$maintainer_harness"
        maintainer_preamble_network=""
        [[ "${maintainer_network:-}" == "sealed" ]] && maintainer_preamble_network=sealed
    fi
fi

# The model-specific layer, applied after every generated block above and
# immediately before that leg's own task text: the environment blocks say
# where the agent is, this says how THIS model should behave in THIS leg,
# and the task text says what to do. $1 is the leg -- implement, review or
# fix. A no-op when that leg matched no fragment, which is the default on a
# machine with no prompts directory configured -- so this function costs the
# rendered prompt nothing when the feature is unused. See
# docs/prompt-overlays.md; no fragment for any model ships here.
fs_emit_prompt_overlay() {
    local leg="$1"
    local frags="${prompt_overlay_fragments[$leg]:-}"
    [[ -n "$frags" ]] || return 0
    printf '\n## Model-specific notes\n\n'
    printf 'A machine-local overlay applies here (see docs/prompt-overlays.md).\n'
    printf 'Fragments, general first: %s\n' "${frags//$'\n'/,}"
    local rel
    while IFS= read -r rel; do
        printf '\n'
        cat -- "$prompt_overlay_dir/$rel"
    done <<<"$frags"
}

# Composed pipelines may seat every review, maintainer and fix leg
# differently.  Their prompts are rendered in the launcher, before the
# runner exists, so resolve this small overlay bucket at the call site rather
# than reusing the fixed-tier bucket keyed only by the legacy scalars.
fs_emit_step_prompt_overlay() {
    local leg="$1" step_harness="$2" step_network="$3" step_model="$4" model_frag=""
    local rel candidates=() fragments=()
    [[ -n "$step_model" ]] && model_frag="${step_model//\//_}"
    candidates=("all.md" "harness/$step_harness.md")
    [[ "$step_harness" == pi && "$step_network" == sealed ]] && candidates+=("harness/pi-local.md")
    candidates+=("network/$step_network.md")
    [[ -n "$model_frag" ]] && candidates+=("model/$model_frag.md")
    candidates+=("$leg/all.md")
    [[ -n "$model_frag" ]] && candidates+=("$leg/model/$model_frag.md")
    for rel in "${candidates[@]}"; do
        [[ -f "$prompt_overlay_dir/$rel" ]] && fragments+=("$rel")
    done
    (( ${#fragments[@]} )) || return 0
    printf '\n## Model-specific notes\n\n'
    printf 'A machine-local overlay applies here (see docs/prompt-overlays.md).\n'
    printf 'Fragments, general first: %s\n' "$(IFS=,; printf '%s' "${fragments[*]}")"
    for rel in "${fragments[@]}"; do printf '\n'; cat -- "$prompt_overlay_dir/$rel"; done
}

# The run-dir copy of the plan leg's output, which the walker writes once
# the plan leg finishes; empty when the run has no plan step. Every later
# leg embeds it, and every preamble but the plan leg's reserves plan.md.
plan_file=""
if [[ "$preset_is_legacy_shaped" != true ]]; then
    for ((preset_k = 1; preset_k <= preset_step_count; preset_k++)); do
        if [[ "${preset_step_action[$preset_k]}" == plan ]]; then
            plan_file="$run_dir/plan.md"
            break
        fi
    done
fi

# Whether THIS run was asked to resume a prior conversation, across both id
# modes: --resume-session names one to discover-then-resume (claude, codex),
# --session-id supplies one for a create-if-missing harness (pi) where the
# id being non-empty is itself the request, first wake included -- the "if
# you see no earlier conversation above this hand-off" disclaimer in the
# text below already covers a pi first-wake create with no continuation
# story to tell.
resume_named=false
[[ -n "$resume_session" || -n "$session_id_arg" ]] && resume_named=true

# handoff.md is step 1's own prompt for a composed pipeline too (the
# composed seat loop only fills run_step_prompt for review/maintain
# roles; the code role always reads handoff_copy, same as a legacy
# pipeline's implement leg) -- so on a composed --k8s run this must
# describe step 1's REAL seat, not $harness/$preamble_network, which are
# the phantom legacy seat's values here (and $harness in particular is
# "pi" by the --k8s harness default above, regardless of what step 1's
# agent actually is).
handoff_render_harness="$harness"
handoff_render_network="$preamble_network"
if [[ "$k8s_runner_mode" == true ]]; then
    handoff_render_harness="$composed_step1_harness"
    [[ "$handoff_render_harness" == "pi-local" ]] && handoff_render_harness="pi"
    handoff_render_network="gated"
fi

{
    fs_emit_prompt_preamble "$clone_dir" "$inbox_dir" "$handoff_render_harness" \
        "$handoff_render_network" \
        "$outbox_dir" "$prompt_inbox_write" "$outbox_max_bytes" "${plan_file:-}"
    # A resumed session is the one case where the preamble above contradicts
    # something already in the model's context: the earlier part of this
    # conversation ran in a DIFFERENT sandbox and names that sandbox's clone,
    # inbox and outbox, its branch, and commits it made there -- none of which
    # exist here. Only the transcript crosses over. Say so once, right after
    # the paths it supersedes, because the failure is otherwise silent in the
    # wrong direction: a reply written to the remembered outbox path is an
    # ENOENT the agent can see, but reasoning from files it committed on an
    # earlier wake and cannot find now looks like the work was lost.
    # Only the coding leg gets this. A review, maintainer or fix leg is a
    # fresh session by construction and has nothing stale to correct, and a
    # --refresh-at continuation runs in THIS sandbox, with these paths.
    if [[ "$resume_named" == true ]] && [[ "$clone_reused" != true ]]; then
        cat <<EOF

## This session is a continuation

This conversation began in an earlier run, in a different sandbox, and is
being resumed here. Its transcript carried over. Nothing else did.

If you see no earlier conversation above this hand-off, the resume fell back
to a fresh session and the rest of this section does not apply to you: you
are starting clean.

Otherwise, treat every path, branch and commit from the earlier part of this
conversation as stale:

- The clone, the operator inbox and the artifact outbox are at the absolute
  paths named above and nowhere else. The earlier run's directories are gone;
  writing a reply or an artifact to a remembered path fails with
  "No such file or directory".
- The branch is \`$branch\`. It was created for this run: it is not the
  earlier run's branch and does not build on it.
- So work you committed on an earlier wake is **not reachable from HEAD here**.
  It is not lost: each earlier run's branch was fetched back into the origin
  repository, so it is in this clone as a remote-tracking ref. \`git branch -r\`
  lists them, \`git log\`/\`git show\` read one, and \`git cherry-pick\`/\`git merge\`
  bring it forward. Check the tree before you trust a memory of writing a file.
EOF
    elif [[ "$resume_named" == true ]] && [[ "$clone_reused" == true ]]; then
        cat <<EOF

## This session is a continuation

This conversation began in an earlier run, in a different sandbox, and is
being resumed here. Its transcript carried over. So did more than usual this
time:

If you see no earlier conversation above this hand-off, the resume fell back
to a fresh session and the rest of this section does not apply to you: you
are starting clean.

Otherwise:

- The clone is the SAME directory as the earlier run's: \`$clone_dir\`. It did
  not move. Only the operator inbox and the artifact outbox are at new
  absolute paths this wake, named above.
EOF
        if [[ -z "$checkout_ref" ]]; then
            cat <<EOF
- The branch is \`$branch\`, a new name, but it was started at the earlier
  run's own branch tip -- so anything you committed on an earlier wake is
  already on this branch's history. \`git log\` shows it directly; there is no
  remote-tracking ref to go hunting through.
EOF
        else
            cat <<EOF
- The branch is \`$branch\`, a new name, but this run was given
  \`--checkout $checkout_ref\`, which pins its start point at that ref
  instead of the earlier wake's branch tip. Commits from that earlier wake
  may not be reachable from this branch's history at all. \`git branch\`
  lists the earlier wake's branch name in this same local repository --
  check there, and with \`git log <that-branch>\`, before assuming a commit
  from an earlier wake exists on HEAD.
EOF
        fi
    elif [[ "$clone_reused" == true ]]; then
        # --clone-dir has no session-resume-capability restriction, but
        # $resume_named does: a seat with --clone-dir and no session request
        # at all reuses this same workspace with no transcript to resume,
        # and without this branch it gets nothing but the generic
        # "throwaway, ephemeral" preamble above -- wrong for a workspace
        # that persists and already carries an earlier wake's commits.
        cat <<EOF

## This workspace is not new

This session has no earlier conversation to resume, but the clone is not new
either: \`$clone_dir\` is the SAME directory an earlier wake used, and its git
history is still there.

EOF
        if [[ -z "$checkout_ref" ]]; then
            cat <<EOF
- The branch is \`$branch\`, a new name, but it was started at an earlier
  wake's own branch tip, so anything committed on an earlier wake is already
  on this branch's history. \`git log\` shows it directly.
EOF
        else
            cat <<EOF
- The branch is \`$branch\`, a new name, but this run was given
  \`--checkout $checkout_ref\`, which pins its start point at that ref
  instead of an earlier wake's branch tip. Commits from earlier wakes may
  not be reachable from this branch's history at all.
EOF
        fi
        cat <<EOF
- \`git branch\` may list other branches from earlier wakes in this same
  workspace; they are this repository's own history, not a different
  sandbox's.
EOF
    fi
    if (( services_enabled )); then
        cat <<EOF

## Per-run services are up

This repository sets up services for the sandbox, and they are running now on
the host. The clone holds an env file, \`.env.sandbox\`, that points the
project's configuration at them over unix sockets. Use it the way the project
expects — most projects read it as \`ENVFILE=.env.sandbox <command>\`, or by
sourcing it; check the project's own CLAUDE.md.

The services listen on unix sockets under:

    $sockets_dir

A client that speaks a unix socket connects to it directly. A client that can
only reach a service over TCP on localhost needs a relay first — run this in
the background, once per such service, before starting the client:

    socat TCP-LISTEN:<port>,fork,bind=127.0.0.1 UNIX:$sockets_dir/<name>.sock &

\`socat\` is already on PATH here. The socket names, the ports and the env-file
convention are the project's; its CLAUDE.md or the services hook documents them.
EOF
    fi
    fs_emit_browser_section
    fs_emit_prompt_overlay implement
    fs_emit_headless_turn_section "$history_owner" "$wake_reply_outbox" "${finalize_script_file:+1}" \
        "${cover_only_base:+$outbox_dir}"
    printf '\n---\n\n'
    cat -- "$handoff_file"
} > "$handoff_copy.part"
# Assemble into a temp name and rename, rather than redirect straight onto the
# destination. A redirection truncates before the `cat` above reads, so a caller
# that passed this very path as its handoff would have its prompt destroyed and
# replaced by the preamble alone. `cp` used to make that case an error; building
# beside the destination keeps it correct instead.
mv -- "$handoff_copy.part" "$handoff_copy"

# The --review-loop and --maintainer-loop prompts. All are generated here,
# beside the handoff and with the same build-then-rename discipline, because
# everything they have to name — the clone, the inbox, the bound skill, the
# base commit — is known now and known nowhere else. The runner only feeds
# them to a session; it composes no prompt text of its own beyond appending
# the verdict to the fix header.
#
# The verdict lands in the clone's .git. That directory is writable, and git
# tracks nothing under it, so a leg running `git add -A` cannot commit the
# verdict by accident — the same reason a pi session lives there.
review_prompt=""
fix_prompt_header=""
review_verdict_file=""
maintainer_prompt=""
maintainer_verdict_file=""
# Read by the review and maintainer prompt builders below.
review_prompt_flavor=spec
[[ "$review_only" == true ]] && review_prompt_flavor=review-only
# The review leg's own wording, when a read-only maintain leg reads it next.
review_leg_flavor="$review_prompt_flavor"
[[ "$review_only" == true ]] && (( maintainer_loop_cap > 0 )) \
    && review_leg_flavor=review-only-maintained
# Survives the cap-scalar retirement -- see the justification on
# maintainer_loop_cap's read above (fixed-name legacy artifact, not a
# run_step_kind gate a composed step could also satisfy).
if (( review_loop_cap > 0 )); then
    review_prompt="$run_dir/review-prompt.md"
    review_verdict_file="$clone_dir/.git/review-verdict.md"
    fs_reject_unsafe_chars "$review_prompt" "$review_verdict_file" \
        "$review_skill_dir"
    # --review-only is the one mode where $handoff_file is not the branch's
    # spec: the branch was built elsewhere, against a spec this sandbox
    # never had, and what was passed in instead is a review brief written
    # for this run. fs_emit_review_prompt_body's default "spec" flavor
    # would tell the reviewer to treat that brief as the spec and report
    # its own "what to look at" language as missing work -- see
    # fs_emit_handoff_spec_section. The maintainer prompt below (a
    # read-only pipeline's maintain step) takes the same flavor. The
    # fix-header site just below is gated on review_loop_cap > 0, which
    # --review-only forces to 1, so it would render too. A review-only run
    # can never build a fix leg -- a FINDINGS verdict ends the run -- so
    # that site is gated off there outright rather than flavored. The k8s
    # path refuses --review-only.
    {
        fs_emit_prompt_preamble "$clone_dir" "$inbox_dir" \
            "$review_preamble_harness" "$review_preamble_network" "$outbox_dir" \
            "$prompt_inbox_write" "$outbox_max_bytes" "${plan_file:-}"
        fs_emit_prompt_overlay review
        fs_emit_review_prompt_body "$branch" "$base_sha" "$review_skill_dir" \
            "$review_verdict_file" "$inbox_dir" "$handoff_file" \
            "$review_leg_flavor"
        [[ -z "$review_brief_copy" ]] || fs_emit_review_brief_section "$review_brief_copy"
    } > "$review_prompt.part"
    mv -- "$review_prompt.part" "$review_prompt"
fi
# The fix header serves every fix leg that runs on the implement harness --
# the default for both loops -- so it is built when either loop is on. A
# preset fix seat runs its legs on its own harness, whose addendum-delivery
# and network facts may differ, so each seat that is set gets a header of
# its own, built the same way with its own preamble arguments.
#
# Except in review-only mode, which forces review_loop_cap to 1 and so
# would otherwise satisfy this condition. That run has no fix leg to serve
# -- the loop breaks on FINDINGS and ends the run -- and the header it
# would write is rendered against the review brief as if the brief were
# the branch's spec, which is exactly what the review prompt's flavor
# exists to avoid. Nothing would read it; it is skipped rather than
# flavored.
if [[ "$review_only" != true ]] \
    && (( review_loop_cap > 0 || maintainer_loop_cap > 0 )); then
    fix_prompt_header="$run_dir/fix-prompt-header.md"
    fs_reject_unsafe_chars "$fix_prompt_header"
    {
        fs_emit_prompt_preamble "$clone_dir" "$inbox_dir" "$harness" "$preamble_network" \
            "$outbox_dir" "$prompt_inbox_write" "$outbox_max_bytes" "${plan_file:-}"
        fs_emit_prompt_overlay fix
        fs_emit_fix_prompt_body "$branch" "$base_sha" "$handoff_file" "$history_owner" "$wake_reply_outbox" "${finalize_script_file:+1}" \
            "$review_brief_copy"
    } > "$fix_prompt_header.part"
    mv -- "$fix_prompt_header.part" "$fix_prompt_header"
fi
fxr_fix_prompt_header=""
if [[ -n "$fix_harness" ]] && (( review_loop_cap > 0 )); then
    fxr_fix_prompt_header="$run_dir/fix-prompt-header-fxr.md"
    fs_reject_unsafe_chars "$fxr_fix_prompt_header"
    {
        fs_emit_prompt_preamble "$clone_dir" "$inbox_dir" "$fix_harness" \
            "$fxr_preamble_network" "$outbox_dir" "$prompt_inbox_write" "$outbox_max_bytes" "${plan_file:-}"
        fs_emit_prompt_overlay fix
        fs_emit_fix_prompt_body "$branch" "$base_sha" "$handoff_file" "$history_owner" "$wake_reply_outbox" "${finalize_script_file:+1}" \
            "$review_brief_copy"
    } > "$fxr_fix_prompt_header.part"
    mv -- "$fxr_fix_prompt_header.part" "$fxr_fix_prompt_header"
fi
fxm_fix_prompt_header=""
if [[ -n "$mntfix_harness" ]] && (( maintainer_loop_cap > 0 )); then
    fxm_fix_prompt_header="$run_dir/fix-prompt-header-fxm.md"
    fs_reject_unsafe_chars "$fxm_fix_prompt_header"
    {
        fs_emit_prompt_preamble "$clone_dir" "$inbox_dir" "$mntfix_harness" \
            "$fxm_preamble_network" "$outbox_dir" "$prompt_inbox_write" "$outbox_max_bytes" "${plan_file:-}"
        fs_emit_prompt_overlay fix
        fs_emit_fix_prompt_body "$branch" "$base_sha" "$handoff_file" "$history_owner" "$wake_reply_outbox" "${finalize_script_file:+1}" \
            "$review_brief_copy"
    } > "$fxm_fix_prompt_header.part"
    mv -- "$fxm_fix_prompt_header.part" "$fxm_fix_prompt_header"
fi
# The maintainer prompt is the static base of every maintainer leg's prompt:
# its per-iteration copy is built in the runner the way the review leg's is,
# with the earlier legs' unfollowed addenda embedded, because the same
# fs_archive_inbox move applies to a maintainer leg as to a review leg.
if (( maintainer_loop_cap > 0 )); then
    maintainer_prompt="$run_dir/maintainer-prompt.md"
    maintainer_verdict_file="$clone_dir/.git/maintainer-verdict.md"
    fs_reject_unsafe_chars "$maintainer_prompt" "$maintainer_verdict_file"
    # Whether the prompt may tell the leg that an inner review already read
    # the diff. --maintainer-loop is supported without --review-loop, where
    # the maintainer is the branch's only review; the lib carries the two
    # wordings (see fs_emit_maintainer_prompt_body).
    mnt_inner_review=no
    (( review_loop_cap > 0 )) && mnt_inner_review=yes
    {
        fs_emit_prompt_preamble "$clone_dir" "$inbox_dir" \
            "$maintainer_preamble_harness" "$maintainer_preamble_network" \
            "$outbox_dir" "$prompt_inbox_write" "$outbox_max_bytes" "${plan_file:-}"
        fs_emit_prompt_overlay maintainer
        fs_emit_maintainer_prompt_body "$branch" "$base_sha" \
            "$maintainer_verdict_file" "$inbox_dir" "$mnt_inner_review" \
            "$handoff_file" "$review_prompt_flavor"
        [[ -z "$review_brief_copy" ]] || fs_emit_review_brief_section "$review_brief_copy"
    } > "$maintainer_prompt.part"
    mv -- "$maintainer_prompt.part" "$maintainer_prompt"
fi

# The tidy leg's static prompt base, built beside the maintainer prompt for
# the same reason: everything it names (the clone, the inbox) is known now.
# Built only when this run's last pipeline step is a maintain step
# (history_owner) -- the runner appends the approved head and, when the run
# has a plan, the plan section, once the maintain step actually approves
# (see the runner's tidy block); this static base never changes per run.
tidy_prompt=""
if [[ "$history_owner" == maintainer ]]; then
    tidy_prompt="$run_dir/tidy-prompt.md"
    fs_reject_unsafe_chars "$tidy_prompt"
    {
        fs_emit_prompt_preamble "$clone_dir" "$inbox_dir" \
            "$maintainer_preamble_harness" "$maintainer_preamble_network" \
            "$outbox_dir" "" "$outbox_max_bytes" "${plan_file:-}"
        fs_emit_prompt_overlay maintainer
        fs_emit_tidy_prompt_body "$branch" "$base_sha" "$handoff_file"
    } > "$tidy_prompt.part"
    mv -- "$tidy_prompt.part" "$tidy_prompt"
fi

# run_step_prompt (declared empty at the run_step_* compile point above,
# before any prompt file existed yet) is filled in now that every prompt
# file this launcher builds actually exists. A code step's prompt is never
# a file the launcher writes -- it is the handoff itself, rebuilt by the
# runner for each pass (see run_leg's "code" caller, which reads
# "$handoff" directly) -- so it stays "" for both shapes here, same as the
# compile point left it.
#
# Legacy steps just point at the fixed-tier files already built above:
# $review_prompt and $maintainer_prompt were sized and named for exactly
# one review/maintainer leg each, the same leg run_step_kind's "review"/
# "maintainer" entry describes for a legacy-shaped run, so this is a
# pointer copy, not a rebuild.
#
# A composed step gets a prompt file of its own instead of reusing those:
# $review_prompt/$maintainer_prompt are sized for the ONE fixed-tier leg a
# legacy run has of each kind, built against that leg's own preamble
# harness/network -- a composed pipeline can seat more than one review or
# maintain step, each on its own harness, so every step needs its own
# build-then-rename file, following the same discipline as the block
# above. The walker reads run_step_prompt for every step of every run, so
# every branch below must leave it pointing at a real file.
#
if [[ "$preset_is_legacy_shaped" == true ]]; then
    for ((rsp_k = 1; rsp_k <= run_step_count; rsp_k++)); do
        case "${run_step_kind[rsp_k]}" in
            review) run_step_prompt[rsp_k]="$review_prompt" ;;
            maintainer) run_step_prompt[rsp_k]="$maintainer_prompt" ;;
        esac
    done
else
    for ((preset_k = 1; preset_k <= preset_step_count; preset_k++)); do
        preset_k_agent="${preset_step_agent[$preset_k]}"
        preset_k_preamble_harness="${preset_agent_harness[$preset_k_agent]}"
        preset_k_resolved_harness_var="s${preset_k}_harness"
        preset_k_resolved_model_var="s${preset_k}_model"
        preset_k_preamble_network=""
        [[ "${preset_agent_network[$preset_k_agent]}" == "sealed" ]] \
            && preset_k_preamble_network=sealed
        # Same pi-local expansion as pipeline.json's composed branch above:
        # a step seated on the alias is genuinely sealed even though the
        # preset's own network key is empty, and the preamble's "no network"
        # section (keyed on $preset_k_preamble_network alone) has to know
        # that or a sealed agent never gets told it has no network.
        if [[ "$preset_k_preamble_harness" == "pi-local" ]]; then
            preset_k_preamble_harness="pi"
            preset_k_preamble_network="sealed"
        fi
        # A --k8s composed run refuses a sealed seat outright at launch
        # (pi-local has no cluster-sealed counterpart), so this step's
        # network here is never genuinely "sealed" -- it is "gated": a
        # cluster pod's egress is allowed only to DNS and the model
        # proxy, a real but different restriction fs_emit_prompt_preamble
        # has its own section for.
        [[ "$k8s_runner_mode" == true ]] && preset_k_preamble_network="gated"
        case "${preset_step_action[$preset_k]}" in
            review)
                step_k_prompt="$run_dir/step-${preset_k}-prompt.md"
                step_k_verdict_file="$clone_dir/.git/s${preset_k}-verdict.md"
                fs_reject_unsafe_chars "$step_k_prompt" "$step_k_verdict_file"
                # A read-only pipeline has no fix leg; a review step that a
                # later step builds on says so.
                step_k_review_flavor=spec
                if [[ "$preset_ro_multi" == true ]]; then
                    step_k_review_flavor=review-only
                    (( preset_k < preset_step_count )) \
                        && step_k_review_flavor=review-only-continued
                fi
                # fs_emit_prompt_overlay's "review" bucket is computed once,
                # near prompt_overlay_fragments above, from the single
                # legacy review_harness_given/review_network scalars -- it
                # has no idea this is composed step $preset_k specifically,
                # so every composed review step gets the same fragments
                # (the implement leg's, in practice, since a composed
                # preset never sets review_harness_given). This is the same
                # residual bucket-sharing the "fix" comment above already
                # calls out, just inherited here rather than introduced by
                # this loop; giving each composed step its own bucket is a
                # bigger change than this round's, so it stays as-is.
                {
                    fs_emit_prompt_preamble "$clone_dir" "$inbox_dir" \
                        "$preset_k_preamble_harness" "$preset_k_preamble_network" \
                        "$outbox_dir" "$prompt_inbox_write" "$outbox_max_bytes" "${plan_file:-}"
                    fs_emit_step_prompt_overlay review "${!preset_k_resolved_harness_var}" "$preset_k_preamble_network" "${!preset_k_resolved_model_var}"
                    fs_emit_review_prompt_body "$branch" "$base_sha" \
                        "$review_skill_dir" "$step_k_verdict_file" "$inbox_dir" \
                        "$handoff_file" "$step_k_review_flavor"
                    [[ -z "$review_brief_copy" ]] || fs_emit_review_brief_section "$review_brief_copy"
                } > "$step_k_prompt.part"
                mv -- "$step_k_prompt.part" "$step_k_prompt"
                run_step_prompt[preset_k]="$step_k_prompt"
                if [[ "$preset_ro_multi" != true ]]; then
                    step_k_fix_header="$run_dir/${preset_k}-fix-prompt-header.md"
                    {
                        fs_emit_prompt_preamble "$clone_dir" "$inbox_dir" \
                            "${preset_step_fix_harness[$preset_k]}" "${preset_step_fix_network[$preset_k]}" \
                            "$outbox_dir" "$prompt_inbox_write" "$outbox_max_bytes" "${plan_file:-}"
                        preset_k_fix_harness_var="s${preset_k}fix_harness"
                        preset_k_fix_model_var="s${preset_k}fix_model"
                        fs_emit_step_prompt_overlay fix "${!preset_k_fix_harness_var}" "${preset_step_fix_network[$preset_k]}" "${!preset_k_fix_model_var}"
                        fs_emit_fix_prompt_body "$branch" "$base_sha" "$handoff_file" "$history_owner" "$wake_reply_outbox" "${finalize_script_file:+1}" \
                            "$review_brief_copy"
                    } > "$step_k_fix_header.part"
                    mv -- "$step_k_fix_header.part" "$step_k_fix_header"
                    printf -v "s${preset_k}fix_prompt_header" '%s' "$step_k_fix_header"
                fi
                ;;
            maintain)
                step_k_prompt="$run_dir/step-${preset_k}-prompt.md"
                step_k_verdict_file="$clone_dir/.git/s${preset_k}-verdict.md"
                fs_reject_unsafe_chars "$step_k_prompt" "$step_k_verdict_file"
                step_k_maintain_flavor=spec
                if [[ "$preset_ro_multi" == true ]]; then
                    step_k_maintain_flavor=review-only
                    (( preset_k < preset_step_count )) \
                        && step_k_maintain_flavor=review-only-continued
                fi
                # A prior step can be skipped or fail before producing a
                # verdict.  The runner therefore adds the positive inner-
                # review note only when it finds a usable preceding verdict.
                # This static base keeps the truthful first-review wording.
                step_k_inner_review=no
                # Same inherited bucket-sharing as the review arm above:
                # fs_emit_prompt_overlay's "maintainer" bucket is one bucket
                # for every composed maintain step, not one per step.
                {
                    fs_emit_prompt_preamble "$clone_dir" "$inbox_dir" \
                        "$preset_k_preamble_harness" "$preset_k_preamble_network" \
                        "$outbox_dir" "$prompt_inbox_write" "$outbox_max_bytes" "${plan_file:-}"
                    fs_emit_step_prompt_overlay maintainer "${!preset_k_resolved_harness_var}" "$preset_k_preamble_network" "${!preset_k_resolved_model_var}"
                    fs_emit_maintainer_prompt_body "$branch" "$base_sha" \
                        "$step_k_verdict_file" "$inbox_dir" "$step_k_inner_review" \
                        "$handoff_file" "$step_k_maintain_flavor"
                    [[ -z "$review_brief_copy" ]] || fs_emit_review_brief_section "$review_brief_copy"
                } > "$step_k_prompt.part"
                mv -- "$step_k_prompt.part" "$step_k_prompt"
                # The runner can only know at execution time whether an
                # earlier step left a verdict.  Keep a second static base
                # with the matching maintainer role paragraph.
                step_k_inner_prompt="$run_dir/step-${preset_k}-inner-review-prompt.md"
                {
                    fs_emit_prompt_preamble "$clone_dir" "$inbox_dir" \
                        "$preset_k_preamble_harness" "$preset_k_preamble_network" \
                        "$outbox_dir" "$prompt_inbox_write" "$outbox_max_bytes" "${plan_file:-}"
                    fs_emit_step_prompt_overlay maintainer "${!preset_k_resolved_harness_var}" "$preset_k_preamble_network" "${!preset_k_resolved_model_var}"
                    fs_emit_maintainer_prompt_body "$branch" "$base_sha" \
                        "$step_k_verdict_file" "$inbox_dir" yes "$handoff_file" \
                        "$step_k_maintain_flavor"
                    [[ -z "$review_brief_copy" ]] || fs_emit_review_brief_section "$review_brief_copy"
                } > "$step_k_inner_prompt.part"
                mv -- "$step_k_inner_prompt.part" "$step_k_inner_prompt"
                printf -v "s${preset_k}_prompt_inner_review" '%s' "$step_k_inner_prompt"
                run_step_prompt[preset_k]="$step_k_prompt"
                if [[ "$preset_ro_multi" != true ]]; then
                    step_k_fix_header="$run_dir/${preset_k}-fix-prompt-header.md"
                    {
                        fs_emit_prompt_preamble "$clone_dir" "$inbox_dir" \
                            "${preset_step_fix_harness[$preset_k]}" "${preset_step_fix_network[$preset_k]}" \
                            "$outbox_dir" "$prompt_inbox_write" "$outbox_max_bytes" "${plan_file:-}"
                        preset_k_fix_harness_var="s${preset_k}fix_harness"
                        preset_k_fix_model_var="s${preset_k}fix_model"
                        fs_emit_step_prompt_overlay fix "${!preset_k_fix_harness_var}" "${preset_step_fix_network[$preset_k]}" "${!preset_k_fix_model_var}"
                        fs_emit_fix_prompt_body "$branch" "$base_sha" "$handoff_file" "$history_owner" "$wake_reply_outbox" "${finalize_script_file:+1}" \
                            "$review_brief_copy"
                    } > "$step_k_fix_header.part"
                    mv -- "$step_k_fix_header.part" "$step_k_fix_header"
                    printf -v "s${preset_k}fix_prompt_header" '%s' "$step_k_fix_header"
                fi
                # The composed counterpart of the legacy tidy_prompt built
                # above: only the one step history_owner already named (this
                # run's last step) gets one.
                if [[ "$history_owner" == maintainer ]] && (( preset_k == preset_step_count )); then
                    step_k_tidy_prompt="$run_dir/step-${preset_k}-tidy-prompt.md"
                    fs_reject_unsafe_chars "$step_k_tidy_prompt"
                    {
                        fs_emit_prompt_preamble "$clone_dir" "$inbox_dir" \
                            "$preset_k_preamble_harness" "$preset_k_preamble_network" \
                            "$outbox_dir" "" "$outbox_max_bytes" "${plan_file:-}"
                        fs_emit_step_prompt_overlay maintainer "${!preset_k_resolved_harness_var}" "$preset_k_preamble_network" "${!preset_k_resolved_model_var}"
                        fs_emit_tidy_prompt_body "$branch" "$base_sha" "$handoff_file"
                    } > "$step_k_tidy_prompt.part"
                    mv -- "$step_k_tidy_prompt.part" "$step_k_tidy_prompt"
                    printf -v "s${preset_k}_tidy_prompt" '%s' "$step_k_tidy_prompt"
                fi
                ;;
            plan)
                step_k_prompt="$run_dir/step-${preset_k}-prompt.md"
                fs_reject_unsafe_chars "$step_k_prompt"
                {
                    # "" for plan_file: the plan leg must not be told plan.md
                    # is reserved, since it is the one leg that writes it.
                    fs_emit_prompt_preamble "$clone_dir" "$inbox_dir" \
                        "$preset_k_preamble_harness" "$preset_k_preamble_network" \
                        "$outbox_dir" "$prompt_inbox_write" "$outbox_max_bytes" ""
                    fs_emit_step_prompt_overlay plan "${!preset_k_resolved_harness_var}" "$preset_k_preamble_network" "${!preset_k_resolved_model_var}"
                    fs_emit_plan_prompt_body "$branch" "$base_sha" \
                        "$outbox_dir/plan.md" "$handoff_file"
                } > "$step_k_prompt.part"
                mv -- "$step_k_prompt.part" "$step_k_prompt"
                run_step_prompt[preset_k]="$step_k_prompt"
                ;;
        esac
    done
fi

# --refresh-at's continuation prompt: just the preamble, built once here for
# the same reason review_prompt and fix_prompt_header are -- everything it
# names (the clone, the inbox) is known now and known nowhere else, and the
# runner has no access to fs_emit_prompt_preamble at all, since it is a
# standalone generated script. The runner appends the "this is continuation
# N" line and that leg's own hand-off at runtime, the same way it appends the
# verdict to fix_prompt_header above.
continuation_prompt_header=""
if (( refresh_enabled )); then
    continuation_prompt_header="$run_dir/continuation-prompt-header.md"
    fs_reject_unsafe_chars "$continuation_prompt_header"
    {
        fs_emit_prompt_preamble "$clone_dir" "$inbox_dir" "$harness" "$preamble_network" \
            "$outbox_dir" "$prompt_inbox_write" "$outbox_max_bytes" "${plan_file:-}"
        fs_emit_headless_turn_section "$history_owner" "$wake_reply_outbox" "${finalize_script_file:+1}" \
            "${cover_only_base:+$outbox_dir}"
    } > "$continuation_prompt_header.part"
    mv -- "$continuation_prompt_header.part" "$continuation_prompt_header"
fi
}
if [[ "$k8s_runner_mode" == true ]]; then
    # "pod" names the process that actually watches the inbox there (no
    # hook system reaches a pi leg, and even a claude leg's hook state is
    # fresh per leg -- see fork-sandbox-k8s-leg.sh), so the addendum-
    # delivery wording in every rendered prompt names it correctly.
    fs_render_leg_prompts "pod"
else
    fs_render_leg_prompts ""
fi

# The run-log appender, resolved to an absolute path for the same reason the
# wrapper is. Optional on purpose: a machine without it skips the append
# rather than failing the run. Never resolved in runner mode: the pod has
# no run-log append mechanism of its own -- that is host-side only, via
# fs_record_run_log on collect (see docs/kubernetes-runs.md).
if [[ "$k8s_runner_mode" == true ]]; then
    run_log_bin=""
else
    run_log_bin="$(command -v sandbox-run-log.py 2>/dev/null || true)"
    [[ -n "$run_log_bin" ]] || run_log_bin="$HOME/.claude/scripts/sandbox-run-log.py"
    run_log_bin="$(fs_snapshot_path "$run_log_bin")"
    [[ -x "$run_log_bin" ]] || run_log_bin=""
fi

# Which of the two claude settings files a leg gets, by fs_build_sandbox_cmd's
# own prefix argument: "rev" and "mnt" (the fixed, named --review-harness/
# --maintainer-harness seats) are always read-only; a composed "s<K>" step is
# read-only when run_step_kind[K] (populated above, before this function is
# ever called) is anything but "code" -- review, maintainer and plan steps
# alike. Every other prefix -- "impl", "fxr", "fxm", and any "s<K>fix" fix
# seat -- is an editing leg, since a fix seat's whole job is to commit a fix.
# Printed rather than returned by nameref: every caller wants the one string,
# and command substitution is clearer at each of the few call sites than a
# nameref out-param would be here.
fs_leg_settings_for_prefix() {
    local prefix="$1"
    case "$prefix" in
        rev|mnt)
            printf '%s' "$inbox_settings_ro"
            return 0
            ;;
    esac
    if [[ "$prefix" =~ ^s([0-9]+)$ ]]; then
        local step_k="${BASH_REMATCH[1]}"
        if [[ "${run_step_kind[$step_k]:-}" != code ]]; then
            printf '%s' "$inbox_settings_ro"
            return 0
        fi
    fi
    printf '%s' "$inbox_settings"
}

# Walks a sandbox_cmd array (by name, via nameref) built for an editing leg
# and swaps $inbox_settings for $inbox_settings_ro wherever it appears --
# used right after review_sandbox_cmd/maintainer_sandbox_cmd are copied
# verbatim from the implement leg's own (editing) sandbox_cmd, below, since a
# default (no --review-harness/--maintainer-harness) review or maintainer leg
# is read-only even though the command it starts from is not. A no-op when
# $inbox_settings is empty, which is every run whose implement harness is not
# claude (fs_build_sandbox_cmd never wrote the flag into the array at all).
fs_use_readonly_settings() {
    local -n settings_arr="$1"
    [[ -n "$inbox_settings" ]] || return 0
    local i
    for i in "${!settings_arr[@]}"; do
        if [[ "${settings_arr[$i]}" == "$inbox_settings" ]]; then
            settings_arr[i]="$inbox_settings_ro"
        fi
    done
    return 0
}

# The inverse: walks a sandbox_cmd array built for a read-only leg (a
# review/maintainer seat, fixed or composed) and swaps $inbox_settings_ro
# back to $inbox_settings -- used to build the tidy leg's own command from
# a copy of the maintain seat's command, below. The tidy leg rewrites the
# branch's own history, so it needs the commit guard the editing settings
# file installs, same as every other leg that commits. A no-op under the
# same condition as fs_use_readonly_settings.
fs_use_editing_settings() {
    local -n editing_settings_arr="$1"
    [[ -n "$inbox_settings" ]] || return 0
    local i
    for i in "${!editing_settings_arr[@]}"; do
        if [[ "${editing_settings_arr[$i]}" == "$inbox_settings_ro" ]]; then
            editing_settings_arr[i]="$inbox_settings"
        fi
    done
    return 0
}

# Builds one harness's full sandbox_cmd argv from fs_resolve_harness's
# "${prefix}_*" output, plus every bind flag that is the same regardless of
# which harness runs -- the alternates, the node toolchain, provision-ro,
# the services socket, the review kit, --context-ro, the inbox and the
# outbox, and --sandbox-args. Those shared flags are not captured
# into a separate array first: they are read straight off the same globals
# fs_node_provision, fs_provision_ro and the services/inbox/outbox setup
# above already computed once, in the same order, on every call -- so a
# call for "impl" and a call for "rev" can never disagree about them,
# without a second array to keep in sync by hand. $1 is the prefix; $2 is
# the name of the array to write the built command into. $3 is this argv's
# claude transcript-store mode -- "none" (the default), "state" or "resume",
# see the --session-state block below -- and is the one input that is NOT a
# property of the harness: two legs of the same harness need different
# answers, so the caller states which.
fs_build_sandbox_cmd() {
    local prefix="$1" out_name="$2" session_mode="${3:-none}"

    local -n b_harness="${prefix}_harness"
    local -n b_model="${prefix}_model"
    local -n b_extra_args="${prefix}_extra_args"
    local -n b_harness_env_file="${prefix}_harness_env_file"
    local -n b_harness_exec="${prefix}_harness_exec"
    local -n b_harness_sandbox_bin="${prefix}_harness_sandbox_bin"
    # shellcheck disable=SC2178  # -n aliases an array here; shellcheck
    # cannot see through the dynamic target name to know that.
    local -n b_harness_flags="${prefix}_harness_flags"
    # shellcheck disable=SC2178
    local -n b_harness_cmd_src="${prefix}_harness_cmd"
    local -n out="$out_name"
    local -n out_pi_session_dir="${prefix}_pi_session_dir"
    # Only the pi and pi-local arms below set this; claude and codex leave
    # it empty. Pre-set it here rather than leave it unset -- under set -u
    # an unassigned nameref target was never auto-vivified at all, and the
    # compat-copy read of it below would die as an unbound variable.
    out_pi_session_dir=""

    # A local, mutable copy: this prefix's own resolved harness_cmd is
    # appended to below (--session-dir, the codex auth shim), and must not
    # mutate fs_resolve_harness's own recorded result -- a second build for
    # the same prefix (there is none today, but nothing here should assume
    # it can never happen) would otherwise pick up the previous build's
    # additions too.
    local -a harness_cmd=("${b_harness_cmd_src[@]}")

    # A --k8s pod seat: no sandbox backend, no claude-sandboxed/pi wrapper
    # -- fork-sandbox-k8s-leg.sh, staged under the run dir's own scripts/
    # (runner_script_dir), is this leg's whole command. session_mode is
    # read only for a claude seat (--session-state's composed refusal
    # above only ever lets this through for one): "resume" adds --resume
    # to this leg's own claude argv, exactly as fork-sandbox-k8s-leg.sh's
    # own header comment anticipates; "state" adds nothing here, since
    # claude's argv is identical whether this leg is seeding a fresh
    # conversation or continuing one already under way -- what differs is
    # the transcript store the leg container seeds its $HOME from and
    # snapshots back afterward, which rides a side channel fs_run_leg_split/
    # fork-sandbox-k8s-leg-loop.sh own (see their own comments), not this
    # argv, because the store's CONTENT, not just a flag naming it, has to
    # reach a container this function never runs in.
    if [[ "${k8s_runner_mode:-false}" == true ]]; then
        out=("$runner_script_dir/fork-sandbox-k8s-leg.sh" \
            --harness "$b_harness" --model "$b_model" --clone "$clone_dir" --)
        local -a b_extra_argv=()
        if [[ -n "$b_extra_args" ]]; then
            read -r -a b_extra_argv <<< "$b_extra_args"
        fi
        case "$b_harness" in
            claude)
                if [[ -n "$inbox_settings" ]]; then
                    out+=(--settings "$(fs_leg_settings_for_prefix "$prefix")")
                fi
                if [[ "$session_mode" == resume && -n "$resume_session" ]]; then
                    out+=(--resume "$resume_session")
                fi
                ;;
            pi)
                out_pi_session_dir="$clone_dir/.git/pi-session"
                out+=(--session-dir "$out_pi_session_dir")
                ;;
        esac
        if (( ${#b_extra_argv[@]} )); then
            out+=("${b_extra_argv[@]}")
        fi
        return 0
    fi

    # Resolve the wrapper to an absolute path now. The generated runner
    # executes in the tmux server's environment, and that PATH may not
    # carry ~/.claude/scripts — a server started at login often predates
    # the user's PATH setup. The pre-flight above checked this launcher's
    # environment, which proves nothing about the runner's.
    # A harness may bring its own wrapper: agent-sandboxed for a sealed
    # local-model run, which drives the same sandbox backend with a model
    # bridged in and takes the same bind flags. It is already resolved to
    # an absolute path, for the same reason this one is.
    local sandbox_bin
    if [[ -n "$b_harness_sandbox_bin" ]]; then
        sandbox_bin="$b_harness_sandbox_bin"
    else
        sandbox_bin="$(command -v claude-sandboxed || true)"
        if [[ -z "$sandbox_bin" ]]; then
            sandbox_bin="$HOME/.claude/scripts/claude-sandboxed"
        fi
        sandbox_bin="$(fs_snapshot_path "$sandbox_bin")"
    fi

    # claude-sandboxed stops parsing its own flags at the first argument
    # starting with '-', so its flags and the work dir must come first.
    out=("$sandbox_bin")
    for alt in "${FS_ALTERNATES[@]-}"; do
        [[ -n "$alt" ]] || continue
        out+=(--bind-ro "$alt")
    done
    if (( ${#b_harness_flags[@]} )); then
        out+=("${b_harness_flags[@]}")
    fi
    if (( ${#FS_NODE_FLAGS[@]} )); then
        out+=("${FS_NODE_FLAGS[@]}")
    fi
    if (( ${#FS_PROVISION_RO_FLAGS[@]} )); then
        out+=("${FS_PROVISION_RO_FLAGS[@]}")
    fi
    # The one writable path outside the clone: the per-run services sockets
    # dir. Docker on the host creates the sockets here; the sandbox reaches
    # the services through them and by no other route.
    if (( services_enabled )); then
        out+=(--bind-rw "$sockets_dir")
    fi
    if (( ${#review_kit_flags[@]} )); then
        out+=("${review_kit_flags[@]}")
    fi
    if [[ -n "$context_ro" ]]; then
        out+=(--bind-ro "$context_ro")
    fi
    if [[ -n "$fixtures_dir" ]]; then
        out+=(--bind-ro-at "$fixtures_dir" /fixtures)
        out+=(--setenv FORK_SANDBOX_FIXTURE_DIR=/fixtures)
    fi
    if [[ -n "$attach_dir" ]]; then
        out+=(--bind-ro-at "$attach_dir" /attachments)
    fi
    if [[ -n "$thread_dir" ]]; then
        out+=(--bind-ro-at "$thread_dir" /thread)
    fi
    # The operator inbox, for every harness. Read-only, so this widens
    # nothing the sandbox can write; it is the one path a host can put
    # words into after launch.
    out+=(--bind-ro "$inbox_dir")
    # The artifact outbox: writable, bound on every run -- see the comment
    # where it is created, above.
    out+=(--bind-rw "$outbox_dir")
    if [[ "$b_harness" == codex ]]; then
        # Bound to the caller-supplied durable store only on a leg that may
        # resume or be resumed later (same session_mode/session_state gate
        # as claude's own bind just below, and for the identical reason: a
        # review, maintainer or fix leg's rollout would otherwise become the
        # newest one in the store, and the next wake would resume it instead
        # of the agent).
        if [[ "$session_mode" != none && -n "$session_state" ]]; then
            out+=(--bind-rw-at "$session_state" "$HOME/.codex/sessions")
        else
            out+=(--bind-rw-at "$codex_sessions_dir" "$HOME/.codex/sessions")
        fi
    fi
    # claude's counterpart: the caller-supplied transcript store, bound at
    # the sandbox HOME's ~/.claude/projects by claude-sandboxed itself --
    # only that script knows where the synthetic ~/.claude comes from.
    #
    # $3 decides, because the prefix cannot: "resume" for the first coding
    # leg, "state" for a --refresh-at continuation of it, "none" -- the
    # default, so an unconverted caller gets the safe answer -- for every
    # other leg. A review, maintainer or fix leg is a DIFFERENT conversation
    # with a different prompt, so resuming the implement session into one
    # would be wrong; and letting such a leg merely WRITE into the store
    # would be wrong too, because summary.json reports the newest transcript
    # in it as this run's session_id -- a review leg's transcript would be
    # the newest, and the next wake would resume the reviewer instead of the
    # agent. A continuation leg is the same conversation continued, so it
    # does write there, but it must NOT resume: see where the two derived
    # arrays are built below.
    if [[ "$b_harness" == claude && "$session_mode" != none && -n "$session_state" ]]; then
        out+=(--session-state "$session_state")
        if [[ "$session_mode" == resume && -n "$resume_session" ]]; then
            out+=(--resume-session "$resume_session")
        fi
    fi
    # The credential override applies to every claude leg, independent of
    # session state -- it is a machine/launch-wide fact, not a per-session one.
    if [[ "$b_harness" == claude && -n "$claude_credentials_resolved" ]]; then
        out+=(--claude-credentials "$claude_credentials_resolved")
    fi
    if [[ -n "$sandbox_args" ]]; then
        # Deliberate word splitting: the caller passes a flag string.
        # shellcheck disable=SC2206
        out+=($sandbox_args)
    fi
    # A harness with a command of its own runs through --exec. claude has
    # none, because claude-sandboxed starts it, and pi-local has none
    # either, because agent-sandboxed starts pi — so for both of those what
    # follows the clone dir is the tool's own flags.
    if (( b_harness_exec )); then
        case "$b_harness" in
        pi)
            # pi keeps its session under $HOME, and $HOME here is ephemeral
            # scratch that dies with the sandbox — so the transcript, and the
            # tokens recorded in it, would go with it. Put it inside the
            # clone's .git instead. That is writable, and git tracks
            # nothing under .git, so a session that runs `git add -A`
            # cannot commit it by accident. The runner copies it out at
            # the end. The prompt arrives on stdin, which forces print
            # mode by itself; -p states the intent anyway.
            #
            # --mode json makes print mode emit every AgentSessionEvent as
            # JSONL on stdout instead of just the final text, so
            # events.jsonl holds a real event stream. It changes what the
            # run reports, never what it does: the same print mode, the
            # same session, the same agent loop.
            #
            # pi needs the SAME session_mode gate as claude/codex above,
            # even though its --session-id is create-if-missing rather than
            # discovered: the id is one fixed value for this whole run (the
            # caller's --session-id), so an ungated bind would have a
            # review, fix or maintainer leg write into -- and, since the
            # same id is create-if-missing, effectively resume -- the exact
            # session the coding leg uses, rather than each being its own
            # conversation. Gated, every leg but the coding one falls to the
            # transient clone-local directory below, exactly like
            # claude/codex leave sandbox_cmd itself with no store flags.
            #
            # The bind's SOURCE is the host directory the caller passed
            # (--session-state); its DESTINATION, "$HOME/.pi/sessions", is
            # also what --session-dir must name, because pi runs inside the
            # sandbox and never sees the host path -- only the destination
            # the bind lands it at. out_pi_session_dir stays the host path:
            # it is read back on the host, after the sandbox has exited, for
            # the per-leg accounting and the review/fix/maintainer
            # substitution below, both of which run outside any sandbox.
            if [[ "$session_mode" != none && -n "$session_state" ]]; then
                out+=(--bind-rw-at "$session_state" "$HOME/.pi/sessions")
                out_pi_session_dir="$session_state"
                harness_cmd+=(--session-dir "$HOME/.pi/sessions")
                if [[ -n "$session_id_arg" ]]; then
                    harness_cmd+=(--session-id "$session_id_arg")
                fi
                harness_cmd+=(--mode json -p)
            else
                out_pi_session_dir="$clone_dir/.git/pi-session"
                harness_cmd+=(--session-dir "$out_pi_session_dir" --mode json -p)
            fi
            ;;
        codex)
            # codex wants its credential as a FILE, and the sandbox's $HOME
            # is a fresh, disk-backed scratch directory with nothing in it.
            # The token rides in as an
            # environment variable, which claude-sandboxed keeps out of
            # every command line, and this shim writes it where codex
            # looks. Writing it inside rather than binding it also leaves
            # codex free to rewrite it, which a read-only bind would
            # refuse.
            #
            # The resume splice runs first, replacing the trailing "-" (see
            # fs_resolve_harness's codex arm) with "resume <id> -": same
            # session_mode/resume_session gate as claude's --resume-session
            # above, and the same first-coding-leg-only rule (session_mode
            # is "resume" only there; a --refresh-at continuation gets
            # "state", never "resume").
            if [[ "$session_mode" == resume && -n "$resume_session" ]]; then
                harness_cmd=("${harness_cmd[@]:0:${#harness_cmd[@]}-1}" \
                    resume "$resume_session" -)
            fi
            # shellcheck disable=SC2016  # a program for the sandbox's bash
            harness_cmd=(/bin/bash -c \
                'umask 077; mkdir -p "$HOME/.codex"; printf %s "$CODEX_AUTH_JSON" > "$HOME/.codex/auth.json"; unset CODEX_AUTH_JSON; exec "$@"' \
                codex-auth-shim "${harness_cmd[@]}")
            ;;
        esac
        if [[ "$b_harness" == agy ]]; then
            # The key proxy's socket, on the loopback port the env file's
            # base URL names. The env file is this run's generated one:
            # placeholder key, bridged base URL, nothing else.
            out+=(--bridge "$agy_proxy_sock=$FS_AGY_BRIDGE_PORT")
        fi
        out+=(--exec)
        if [[ "$b_harness" == agy ]]; then
            out+=(--env-file "$agy_sandbox_env")
        elif [[ -n "$b_harness_env_file" ]]; then
            out+=(--env-file "$b_harness_env_file")
        fi
        out+=("$clone_dir" "${harness_cmd[@]}")
        if [[ "$b_harness" == agy ]]; then
            # The whole leg runs under the proxy's guard, on the host: if the
            # proxy stops answering mid-leg, the guard stops the leg and
            # leaves the marker fs_agy_error turns into a clear
            # harness_error, rather than agy retrying into a dead socket.
            out=("$(fs_snapshot_path "$script_dir/fork-sandbox-agy-proxy.py")" guard
                 --socket "$agy_proxy_sock" --dead-marker "$run_dir/agy-proxy.dead"
                 -- "${out[@]}")
        fi
    elif [[ "$b_harness" == "pi-local" ]]; then
        # pi's own flags, in the position claude's go. The session dir is
        # the same trick as the pi harness above: $HOME is ephemeral scratch
        # that dies with the sandbox, and .git is writable but tracked by
        # nothing, so a session running `git add -A` cannot commit the
        # transcript by accident. The runner copies it out at the end.
        #
        # Same session_mode/session_state gate as the pi arm above, now
        # that agent-sandboxed has its own --session-dir/--session-id
        # wiring (see its header): a coding or continuation leg passes
        # them as agent-sandboxed's OWN flags, which bind the durable
        # store into the sandbox and point pi at it there; every other leg
        # falls through to the clone-local marker below, exactly as
        # before this wiring existed.
        if [[ "$session_mode" != none && -n "$session_state" ]]; then
            out+=(--session-dir "$session_state")
            out_pi_session_dir="$session_state"
            if [[ -n "$session_id_arg" ]]; then
                out+=(--session-id "$session_id_arg")
            fi
        else
            out_pi_session_dir="$clone_dir/.git/pi-session"
        fi
        # The work dir here is a throwaway clone, and nothing runs git in
        # it once the sandbox has touched it, so agent-sandboxed's warning
        # about a writable .git would only tell the caller to use this
        # script. agent-sandboxed's own flags -- --session-dir/--session-id
        # just above, when present -- must precede this positional, exactly
        # like every other agent-sandboxed flag.
        out+=(--no-git-warning "$clone_dir")
        if (( ${#harness_cmd[@]} )); then
            out+=("${harness_cmd[@]}")
        fi
        # --mode json for the same reason as the pi arm above: a real
        # event stream in events.jsonl, and no change to how the session
        # runs. On the durable-store path, --session-dir was already named
        # above as agent-sandboxed's own flag; naming it again here would
        # forward a SECOND, conflicting --session-dir to pi as a plain
        # agent argument.
        if [[ "$session_mode" != none && -n "$session_state" ]]; then
            out+=(--mode json -p)
        else
            out+=(--session-dir "$out_pi_session_dir" --mode json -p)
        fi
    else
        out+=("$clone_dir" --dangerously-skip-permissions)
        # --print exits when the work is done and never shows a dialog.
        # stream-json needs --verbose to emit anything beyond the final
        # result.
        out+=(--print --verbose --output-format stream-json)
        # The operator-inbox hooks. --settings loads them on top of
        # whatever the sandbox has, which is nothing: there is no global
        # ~/.claude in here. --include-hook-events puts each hook firing
        # into the event stream, which is how fork-sandbox-status.sh
        # --monitor can report a delivery. It costs two extra log lines
        # per tool call; the log is the only thing that grows.
        if [[ -n "$inbox_settings" ]]; then
            out+=(--settings "$(fs_leg_settings_for_prefix "$prefix")" --include-hook-events)
        fi
        if [[ -n "$b_model" ]]; then
            out+=(--model "$b_model")
        fi
        # Each seat's own claude-args, resolved by the caller into
        # "${prefix}_extra_args" via fs_resolve_harness -- every build picks
        # up its own seat's value, never another seat's.
        if [[ -n "$b_extra_args" ]]; then
            # shellcheck disable=SC2206
            out+=($b_extra_args)
        fi
    fi
}

# A review or maintainer leg without a separately named harness shares the
# implementation sandbox command.  Codex's --codex-args are the one part of
# that command which is explicitly implementation-only, so remove the exact
# suffix fs_resolve_harness placed immediately before its stdin marker before
# either fallback leg patches in its own model.
fs_strip_impl_codex_args() {
    local out_name="$1"
    # shellcheck disable=SC2178  # -n aliases an array here; shellcheck
    # cannot see through the dynamic target name to know that.
    local -n out="$out_name"
    local marker_i start_i i

    (( ${#codex_extra_argv[@]} )) || return 0
    marker_i=$(( ${#out[@]} - 1 ))
    start_i=$(( marker_i - ${#codex_extra_argv[@]} ))
    if (( start_i < 0 )) || [[ "${out[$marker_i]:-}" != "-" ]]; then
        echo "Error: cannot remove implementation-only --codex-args from" >&2
        echo "the fallback leg command: its stdin marker was not final." >&2
        exit 1
    fi
    for i in "${!codex_extra_argv[@]}"; do
        if [[ "${out[$((start_i + i))]}" != "${codex_extra_argv[$i]}" ]]; then
            echo "Error: cannot remove implementation-only --codex-args from" >&2
            echo "the fallback leg command: its argument suffix changed." >&2
            exit 1
        fi
    done
    out=("${out[@]:0:start_i}" "${out[@]:marker_i}")
}

# "sandbox_cmd" is itself the out-array-name passed in, and
# "impl_pi_session_dir" only exists as the nameref inside fs_build_sandbox_cmd
# wrote it into being -- shellcheck cannot trace either through the dynamic
# name, the same false positive noted above fs_resolve_harness's call.
# shellcheck disable=SC2154
{
    fs_build_sandbox_cmd impl sandbox_cmd
    pi_session_dir="$impl_pi_session_dir"
    pi_run_session_dir="$pi_session_dir"
}

# The transcript store belongs to the CODING conversation and to nothing
# else, so it is deliberately absent from sandbox_cmd itself: the review and
# maintainer commands are copies of that array (below), a preset-less fix,
# mntfix or repeat-code leg falls through to it in run_leg, and every one of
# those is a different conversation. Two derived forms carry the flags
# instead, and only on a --session-state run:
#
#   impl_sandbox_cmd -- the first coding leg. Binds the store, and resumes
#     the caller's session into it when --resume-session asked for one.
#   cont_sandbox_cmd -- a --refresh-at continuation leg. Binds the store and
#     never resumes. The continuation prompt tells that leg it is "that
#     fresh session, with none of its memory"; --resume would load the very
#     conversation the refresh exists to drop, so the leg would start at or
#     above the threshold it just crossed and hand off again at once,
#     spending every remaining --refresh-max leg at full price and making no
#     progress. It still WRITES there -- its transcript is then the newest
#     in the store, which is what summary.json reports and a later wake
#     resumes.
#
# "sandbox_cmd" was populated by fs_build_sandbox_cmd's out-nameref just
# above, not by a literal assignment shellcheck can see -- the same false
# positive as the review fallback's below.
# shellcheck disable=SC2154
impl_sandbox_cmd=("${sandbox_cmd[@]}")
cont_sandbox_cmd=("${sandbox_cmd[@]}")
if [[ -n "$session_state" ]]; then
    fs_build_sandbox_cmd impl impl_sandbox_cmd resume
    fs_build_sandbox_cmd impl cont_sandbox_cmd state
    # The CODING leg actually runs impl_sandbox_cmd or cont_sandbox_cmd, not
    # sandbox_cmd -- both builds just above land on the same durable
    # directory (fs_build_sandbox_cmd's pi arm does not vary it by
    # session_mode), so either's out_pi_session_dir names it. pi_session_dir
    # itself is left alone: review and maintainer legs without their own
    # --review-harness/--maintainer-harness fall back to sandbox_cmd (see
    # "rev_pi_session_dir"/"mnt_pi_session_dir" below), so it must keep
    # naming what THAT build used, not this one.
    pi_run_session_dir="$impl_pi_session_dir"
fi

# Review legs may use a stronger or independent model, or -- with
# --review-harness -- a different harness entirely. A different harness
# means a different wrapper, harness_flags and harness_cmd: there is
# nothing in sandbox_cmd to patch, so that whole case is built fresh by
# fs_build_sandbox_cmd from the "rev_*" state fs_resolve_harness resolved
# above, exactly as sandbox_cmd itself was built from "impl_*". Without
# --review-harness, review legs still run the implement harness, and the
# original approach applies: keep a distinct command instead of mutating
# sandbox_cmd in the runner (fix legs deliberately stay on the
# implementation model), patching --review-model into whatever
# harness-specific argv position is legal, since the model flag sits in a
# different region for each harness.
if [[ "$review_harness_given" == true ]]; then
    # "rev_pi_session_dir" ends up set as a side effect (fs_build_sandbox_cmd
    # writes it via its own nameref, same as it does "impl_pi_session_dir"
    # above); nothing further to copy here since the per-leg accounting
    # below reads "rev_pi_session_dir" directly, not a bare compat name.
    fs_build_sandbox_cmd rev review_sandbox_cmd
else
    # "sandbox_cmd" was populated above by fs_build_sandbox_cmd's nameref,
    # not by a literal assignment shellcheck can see -- the same false
    # positive as fs_resolve_harness's "impl_*"/"rev_*" outputs.
    # shellcheck disable=SC2154
    review_sandbox_cmd=("${sandbox_cmd[@]}")
    fs_use_readonly_settings review_sandbox_cmd
    if [[ "$harness" == "codex" ]]; then
        fs_strip_impl_codex_args review_sandbox_cmd
    fi
    if [[ -n "$review_model" ]]; then
        if [[ "$harness" == "claude" ]]; then
            # Last occurrence wins, including over one supplied in --claude-args.
            review_sandbox_cmd+=(--model "$review_model")
        elif [[ "$harness" == "pi" && "$network" == "sealed" ]]; then
            model_flag_i=-1
            workdir_i=-1
            for i in "${!review_sandbox_cmd[@]}"; do
                if [[ "${review_sandbox_cmd[$i]}" == "$clone_dir" ]]; then
                    workdir_i="$i"
                    break
                fi
                [[ "${review_sandbox_cmd[$i]}" == "--model" ]] && model_flag_i="$i"
            done
            if (( model_flag_i >= 0 )); then
                review_sandbox_cmd[model_flag_i+1]="$review_model"
            elif (( workdir_i >= 0 )); then
                review_sandbox_cmd=("${review_sandbox_cmd[@]:0:workdir_i}" --model "$review_model" "${review_sandbox_cmd[@]:workdir_i}")
            else
                echo "Error: cannot place --review-model in the pi-local command:" >&2
                echo "neither --model nor the clone directory was found in it." >&2
                exit 1
            fi
        elif [[ "$harness" == "codex" ]]; then
            model_flag_i=-1
            prompt_i=-1
            for i in "${!review_sandbox_cmd[@]}"; do
                if [[ "${review_sandbox_cmd[$i]}" == "-" ]]; then
                    prompt_i="$i"
                    break
                fi
                [[ "${review_sandbox_cmd[$i]}" == "--model" ]] && model_flag_i="$i"
            done
            if (( model_flag_i >= 0 )); then
                review_sandbox_cmd[model_flag_i+1]="$review_model"
            elif (( prompt_i >= 0 )); then
                review_sandbox_cmd=("${review_sandbox_cmd[@]:0:prompt_i}" --model "$review_model" "${review_sandbox_cmd[@]:prompt_i}")
            else
                echo "Error: cannot place --review-model in the codex command:" >&2
                echo "neither --model nor the '-' prompt marker was found in it." >&2
                exit 1
            fi
        else
            # OpenRouter pi always has this flag, immediately after its provider.
            for i in "${!review_sandbox_cmd[@]}"; do
                if [[ "${review_sandbox_cmd[$i]}" == "--provider" && "${review_sandbox_cmd[$((i+2))]:-}" == "--model" ]]; then
                    review_sandbox_cmd[i+3]="$review_model"
                    break
                fi
            done
        fi
    fi
    # No --review-harness, so the review leg stays on the implement
    # harness in every respect fs_resolve_harness would otherwise have
    # resolved separately -- its session dir (there is only one clone, so
    # only one "$clone_dir/.git/pi-session"), its usage reader, its
    # formatter and its credential file. Falling back to the "impl_*"
    # values here, rather than branching on review_harness_given again
    # everywhere a leg's own accounting reads one of these, means the
    # runner (below) and run_leg can always read "rev_*" for a review leg
    # and get the right answer whether or not --review-harness was given.
    # The session dir is the one exception: on a --session-state run,
    # impl_pi_session_dir has since been overwritten by the resume/state
    # rebuilds above to point at the durable store, but this leg still
    # runs the clone-local marker (it falls back to sandbox_cmd, not
    # impl_sandbox_cmd/cont_sandbox_cmd) -- so it must read pi_session_dir,
    # which was captured right after sandbox_cmd's own "none"-mode build
    # and never touched again.
    rev_pi_session_dir="$pi_session_dir"
    rev_usage_source="$impl_usage_source"
    rev_run_formatter="$impl_run_formatter"
    rev_harness_env_file="$impl_harness_env_file"
    rev_harness_version="$impl_harness_version"
fi

# Maintainer legs follow the review legs' split one-for-one: a named
# --maintainer-harness builds its full command fresh from the "mnt_*" state
# fs_resolve_harness resolved above; the default -- the implement harness --
# reuses the implement sandbox command with only the model patched in. The
# placement of --model is per-harness, and the maintainer model always
# exists (it is required), so this is the review fallback's same walks
# without its empty-model branch.
# Survives the cap-scalar retirement, same reason as the earlier reads:
# maintainer_sandbox_cmd is the fixed legacy maintainer seat's own command,
# never read by a composed maintainer step (which builds "s<K>_sandbox_cmd"
# instead), so this stays a legacy-only read rather than a run_step_kind scan.
if (( maintainer_loop_cap > 0 )); then
    if [[ "$maintainer_harness_given" == true ]]; then
        fs_build_sandbox_cmd mnt maintainer_sandbox_cmd
    else
        # "sandbox_cmd" was populated above by fs_build_sandbox_cmd's nameref
        # -- the same false positive as the review fallback's.
        # shellcheck disable=SC2154
        maintainer_sandbox_cmd=("${sandbox_cmd[@]}")
        fs_use_readonly_settings maintainer_sandbox_cmd
        if [[ "$harness" == "codex" ]]; then
            fs_strip_impl_codex_args maintainer_sandbox_cmd
        fi
        if [[ "$harness" == "claude" ]]; then
            # Last occurrence wins, including over one supplied in --claude-args.
            maintainer_sandbox_cmd+=(--model "$maintainer_model")
        elif [[ "$harness" == "pi" && "$network" == "sealed" ]]; then
            model_flag_i=-1
            workdir_i=-1
            for i in "${!maintainer_sandbox_cmd[@]}"; do
                if [[ "${maintainer_sandbox_cmd[$i]}" == "$clone_dir" ]]; then
                    workdir_i="$i"
                    break
                fi
                [[ "${maintainer_sandbox_cmd[$i]}" == "--model" ]] && model_flag_i="$i"
            done
            if (( model_flag_i >= 0 )); then
                maintainer_sandbox_cmd[model_flag_i+1]="$maintainer_model"
            elif (( workdir_i >= 0 )); then
                maintainer_sandbox_cmd=("${maintainer_sandbox_cmd[@]:0:workdir_i}" --model "$maintainer_model" "${maintainer_sandbox_cmd[@]:workdir_i}")
            else
                echo "Error: cannot place --maintainer-model in the pi-local" >&2
                echo "command: neither --model nor the clone directory was found" >&2
                echo "in it." >&2
                exit 1
            fi
        elif [[ "$harness" == "codex" ]]; then
            model_flag_i=-1
            prompt_i=-1
            for i in "${!maintainer_sandbox_cmd[@]}"; do
                if [[ "${maintainer_sandbox_cmd[$i]}" == "-" ]]; then
                    prompt_i="$i"
                    break
                fi
                [[ "${maintainer_sandbox_cmd[$i]}" == "--model" ]] && model_flag_i="$i"
            done
            if (( model_flag_i >= 0 )); then
                maintainer_sandbox_cmd[model_flag_i+1]="$maintainer_model"
            elif (( prompt_i >= 0 )); then
                maintainer_sandbox_cmd=("${maintainer_sandbox_cmd[@]:0:prompt_i}" --model "$maintainer_model" "${maintainer_sandbox_cmd[@]:prompt_i}")
            else
                echo "Error: cannot place --maintainer-model in the codex" >&2
                echo "command: neither --model nor the '-' prompt marker was" >&2
                echo "found in it." >&2
                exit 1
            fi
        else
            # OpenRouter pi always has this flag, immediately after its provider.
            for i in "${!maintainer_sandbox_cmd[@]}"; do
                if [[ "${maintainer_sandbox_cmd[$i]}" == "--provider" && "${maintainer_sandbox_cmd[$((i+2))]:-}" == "--model" ]]; then
                    maintainer_sandbox_cmd[i+3]="$maintainer_model"
                    break
                fi
            done
        fi
        # No --maintainer-harness, so the maintainer leg stays on the
        # implement harness in every respect -- the same "mnt_*" fallback set
        # as the review leg's, so run_leg can always read it for a maintainer
        # leg. Session dir: same exception as "rev_pi_session_dir" above --
        # read pi_session_dir, not impl_pi_session_dir, since the latter may
        # have since been overwritten to the durable store by a
        # --session-state run's resume/state rebuilds.
        mnt_pi_session_dir="$pi_session_dir"
        mnt_usage_source="$impl_usage_source"
        mnt_run_formatter="$impl_run_formatter"
        mnt_harness_env_file="$impl_harness_env_file"
        mnt_harness_version="$impl_harness_version"
    fi
fi

# The tidy leg's own command: a copy of the maintain seat's own command,
# finalized just above, with its read-only settings file swapped for the
# editing one (fs_use_editing_settings). Built only when this run's last
# pipeline step is a maintain step (history_owner, decided once right after
# the run_step_kind/run_step_count compile) -- never otherwise, so a run
# with no maintain step, or whose maintain step is not last, emits no tidy
# state into run.sh at all, the same "nothing emitted unless built" rule
# maintainer_sandbox_cmd itself follows just above.
if [[ "$history_owner" == maintainer ]]; then
    tidy_sandbox_cmd=("${maintainer_sandbox_cmd[@]}")
    fs_use_editing_settings tidy_sandbox_cmd
fi

# The preset fix seats, when set: each is a full independent build from the
# "fxr_"/"fxm_" state fs_resolve_harness resolved above, exactly as a named
# --review-harness or --maintainer-harness builds fresh. Without a seat, fix
# legs keep reusing the implement command verbatim, as they always have --
# run_leg falls through to it.
if [[ -n "$fix_harness" ]]; then
    fs_build_sandbox_cmd fxr fix_sandbox_cmd
fi
if [[ -n "$mntfix_harness" ]]; then
    fs_build_sandbox_cmd fxm mntfix_sandbox_cmd
fi

# A composed (non-legacy-shaped) preset builds one full command per step,
# the same way a named --review-harness/--maintainer-harness/preset fix seat
# above builds fresh rather than patching sandbox_cmd: every composed step
# has its own resolved harness and model from the parser (never the bare
# --model/--harness override sandbox_cmd's fallback path exists to splice
# in), so there is no patch-the-implement-command case to fall back to here.
# This is the seat-resolution loop's counterpart -- see the "s<K>_*"/
# "s<K>fix_*" resolution above, near fs_resolve_harness's fixed calls -- and
# must run down here instead of alongside it: fs_build_sandbox_cmd is not
# defined yet up there, and its body reads globals (sockets_dir,
# review_kit_flags, inbox_dir, outbox_dir, ...) that this script only
# finishes computing between here and there. session_mode is left at its
# "none" default for every step but one: with --session-state given (only
# possible when preset_session_step_idx names a claude seat -- the
# composed refusal above refuses every other case), the pipeline's own
# first code step ALSO gets two extra arrays -- "s<K>resume_sandbox_cmd"
# ("resume" mode, pass 1 only) and "s<K>cont_sandbox_cmd" ("state" mode,
# its --refresh-at continuations) -- the same way impl_sandbox_cmd/
# cont_sandbox_cmd do for a legacy-shaped run. "s<K>_sandbox_cmd" itself
# stays plain for every step, this one included, so a repeat pass of the
# session step (run through run_leg, not the pass-1 aliasing) never
# touches the store either -- see fork-sandbox-runner.sh's own composed-
# aliasing block for how run_step_kind 1's s<K>resume_sandbox_cmd/
# s<K>cont_sandbox_cmd become impl_sandbox_cmd/cont_sandbox_cmd there.
# Every other step, review/maintain/fix/plan/tidy legs and fix seats
# included, stays "none".
if [[ "$preset_is_legacy_shaped" != true ]]; then
    for ((preset_k = 1; preset_k <= preset_step_count; preset_k++)); do
        # Review-kit binds are added by fs_build_sandbox_cmd, while pi needs
        # its matching --skill argv too.  Fixed review seats get this above;
        # composed review/maintain seats (and their fix seats) need it here.
        if [[ "${preset_step_action[$preset_k]}" != code ]]; then
            for skill_dir in "$HOME/.claude/skills/commit-then-review" "$HOME/.claude/skills/code-review-portable"; do
                [[ -d "$skill_dir" ]] || continue
                if [[ "${preset_agent_harness[${preset_step_agent[$preset_k]}]}" == pi || "${preset_agent_harness[${preset_step_agent[$preset_k]}]}" == pi-local ]]; then
                    declare -n preset_k_cmd="s${preset_k}_harness_cmd"
                    preset_k_cmd+=(--skill "$skill_dir")
                    unset -n preset_k_cmd
                fi
                if [[ "${preset_step_fix_harness[$preset_k]:-}" == pi || "${preset_step_fix_harness[$preset_k]:-}" == pi-local ]]; then
                    declare -n preset_k_fix_cmd="s${preset_k}fix_harness_cmd"
                    preset_k_fix_cmd+=(--skill "$skill_dir")
                    unset -n preset_k_fix_cmd
                fi
            done
        fi
        # The agent kit goes to every pi step, code steps included.
        for skill_dir in "${agent_kit_dirs[@]}"; do
            if [[ "${preset_agent_harness[${preset_step_agent[$preset_k]}]}" == pi || "${preset_agent_harness[${preset_step_agent[$preset_k]}]}" == pi-local ]]; then
                declare -n kit_k_cmd="s${preset_k}_harness_cmd"
                kit_k_cmd+=(--skill "$skill_dir")
                unset -n kit_k_cmd
            fi
            if [[ "${preset_step_action[$preset_k]}" != code \
                && ( "${preset_step_fix_harness[$preset_k]:-}" == pi || "${preset_step_fix_harness[$preset_k]:-}" == pi-local ) ]]; then
                declare -n kit_k_fix_cmd="s${preset_k}fix_harness_cmd"
                kit_k_fix_cmd+=(--skill "$skill_dir")
                unset -n kit_k_fix_cmd
            fi
        done
        # "s<K>_sandbox_cmd" itself is ALWAYS the plain build, with no store
        # flags at all -- run_leg reads it for every repeat pass of this
        # step (kind "code", pass 2+) exactly as it reads the legacy
        # sandbox_cmd for those, so a repeat pass is the fresh conversation
        # run_leg's own comment promises, never a resume of the caller's
        # old one. The session step gets two EXTRA arrays the plain one
        # never touches: "s<K>resume_sandbox_cmd" (pass 1 only, read by the
        # runner's own step-1-style aliasing below) and
        # "s<K>cont_sandbox_cmd" (its --refresh-at continuations).
        fs_build_sandbox_cmd "s${preset_k}" "s${preset_k}_sandbox_cmd"
        if [[ -n "$session_state" && "$preset_k" == "$preset_session_step_idx" ]]; then
            fs_build_sandbox_cmd "s${preset_k}" "s${preset_k}resume_sandbox_cmd" resume
            fs_build_sandbox_cmd "s${preset_k}" "s${preset_k}cont_sandbox_cmd" state
        fi
        if [[ "${preset_step_action[$preset_k]}" != code \
            && "${preset_step_action[$preset_k]}" != plan \
            && "$preset_ro_multi" != true ]]; then
            fs_build_sandbox_cmd "s${preset_k}fix" "s${preset_k}fix_sandbox_cmd"
        fi
        # The composed counterpart of the legacy tidy_sandbox_cmd build
        # above: only the one step history_owner already named (this run's
        # last step, a maintain step, not read-only) gets one, built from
        # that same step's own "s<K>_sandbox_cmd" rather than its fix seat's.
        if [[ "$history_owner" == maintainer ]] && (( preset_k == preset_step_count )); then
            declare -n preset_k_tidy_src="s${preset_k}_sandbox_cmd"
            declare -n preset_k_tidy_dst="s${preset_k}tidy_sandbox_cmd"
            # shellcheck disable=SC2034  # written-through only, via the nameref
            preset_k_tidy_dst=("${preset_k_tidy_src[@]}")
            unset -n preset_k_tidy_src preset_k_tidy_dst
            fs_use_editing_settings "s${preset_k}tidy_sandbox_cmd"
        fi
    done
fi

# tmux rewrites ':' and '.' in a session name without saying so, and a branch
# name may hold either. Fold every character tmux would touch to '-' here, so
# the name this script records is the name tmux actually uses.
session_name="cc-sbx-$(printf '%s' "$branch" | tr -c 'A-Za-z0-9_-' '-')"
# Two runs on different repos may want the same branch name, and an earlier
# --keep-session run may still be sitting there. tmux refuses a duplicate, so
# fall back to the run directory's own unique suffix.
if tmux has-session -t "=$session_name" 2>/dev/null; then
    session_name="$session_name-${run_dir##*.}"
fi

# The runner normally lives in the `tmux-spawn-*.scope` unit tmux's own
# session creates, whose default OOMPolicy=stop means a single runaway tool
# OOM-killed inside the sandbox (e.g. shellcheck on a huge file) stops that
# WHOLE scope -- the runner, its harness, everything -- with no terminal
# event. Wrapping the runner in its OWN transient scope, with
# OOMPolicy=continue, contains that: systemd kills only the offending
# process and the scope (and the runner in it) lives on. `systemd-run
# --scope` registers the CALLING process into the new scope's cgroup and
# then execs the target in place, so this changes no pid, pgid or process
# tree shape that fork-sandbox-stop.sh or the status tooling look at -- see
# their own comments on pid/pgid.
#
# Probed once, here, cheaply: missing systemd-run, or no reachable --user
# manager (macOS, most containers, a bare box), answers "unavailable" rather
# than erroring the launch. Stubbing systemd-run on PATH is how tests drive
# both branches; there is no separate override knob to keep track of.
#
# $run_scope_flag itself was already read and validated well above, beside
# --session-state and --clone-dir (before --dry-run's own exit) -- only ""
# or "off" can reach here.
run_scope_reason=""
run_scope_available=0
run_scope_unit=""
run_scope_cmd=()
run_scope_pane_env=()
# The probe carries every property the real call will, so a MemoryMax the
# user manager cannot apply (no memory controller delegated to it) falls
# back here instead of failing inside the pane, where nothing would notice.
run_scope_props=(-p OOMPolicy=continue)
if [[ -n "$run_memory_max" ]]; then
    run_scope_props+=(-p "MemoryMax=$run_memory_max" -p MemorySwapMax=0)
fi
if [[ "$run_scope_flag" == "off" ]]; then
    run_scope_reason="RUN_SCOPE=off in $limits_env"
elif ! command -v systemd-run >/dev/null 2>&1; then
    run_scope_reason="no systemd-run on PATH"
elif ! systemd-run --user --scope --quiet "${run_scope_props[@]}" true \
        >/dev/null 2>&1; then
    run_scope_reason="no usable 'systemd-run --user --scope ${run_scope_props[*]}' on this host"
else
    run_scope_available=1
fi

# RUN_MEMORY_MAX itself was already read and syntax-checked well above,
# beside --session-state and --clone-dir (before --dry-run's own exit and
# before run_dir exists) -- $run_memory_max here is that already-validated
# value, opt-in and independent of scope availability, so a typo is refused
# at launch even on a host where it would otherwise be silently ignored.

if (( run_scope_available )); then
    # Deterministic from the run dir's own mktemp suffix, so it is both
    # stable for this run and effectively unique across runs -- a relaunch
    # never collides with a unit a previous run left registered. --collect
    # is a second layer on top of that: it drops the unit's bookkeeping the
    # moment it exits, successful or not, so even a same-named leftover
    # can never block a new registration.
    run_scope_unit="fork-sandbox-run-$(printf '%s' "${run_dir##*/}" \
        | tr -c 'A-Za-z0-9_-' '-')"
    run_scope_cmd=(systemd-run --user --scope --quiet --collect \
        "--unit=$run_scope_unit" "${run_scope_props[@]}" --)
    # The probe above ran in THIS process's environment, but a detached run
    # executes as a tmux pane's command instead, and a pane does not inherit
    # the client's environment -- only the tmux server's own, fixed at
    # whenever the server itself started. A server that has been running
    # since before this login (or one started by cron, su, or ssh without
    # pam_systemd) can predate XDG_RUNTIME_DIR/DBUS_SESSION_BUS_ADDRESS
    # entirely, so the probe passing here says nothing about what the pane's
    # own systemd-run will see. Pass both through explicitly by prefixing the
    # pane's own command with `env` -- NOT tmux new-session's `-e`, which
    # does the same thing but only exists from tmux 3.2 on (see upstream
    # tmux's CHANGES, "CHANGES FROM 3.1c TO 3.2"); RHEL/Rocky/Alma 8 (2.7),
    # Debian 11 (3.1c) and Ubuntu 20.04 (3.0a) all predate it, and `-e` on
    # those just fails the whole launch. `env` on the pane's own command
    # line works on any tmux. --foreground needs no such thing since exec
    # below runs in this process's environment directly.
    run_scope_pane_env=()
    [[ -z "${XDG_RUNTIME_DIR:-}" ]] \
        || run_scope_pane_env+=("XDG_RUNTIME_DIR=$XDG_RUNTIME_DIR")
    [[ -z "${DBUS_SESSION_BUS_ADDRESS:-}" ]] \
        || run_scope_pane_env+=("DBUS_SESSION_BUS_ADDRESS=$DBUS_SESSION_BUS_ADDRESS")
elif [[ -n "$run_memory_max" ]]; then
    echo "Warning: $limits_env sets RUN_MEMORY_MAX=$run_memory_max, but this run" >&2
    echo "has no systemd scope ($run_scope_reason) -- launching without it. The" >&2
    echo "memory cap was NOT applied." >&2
fi

# The one-line record of the above, written into sandbox.log by the runner
# itself (see brief_warning's own identical relay just below
# fork-sandbox-runner.sh's sandbox.log truncation) and, more durably, into run.env's own
# scope=/memory_max= fields alongside session= below.
run_scope_note=""
if (( run_scope_available )); then
    run_scope_note="fork-sandbox: running inside systemd scope $run_scope_unit (OOMPolicy=continue"
    if [[ -n "$run_memory_max" ]]; then
        run_scope_note+=", MemoryMax=$run_memory_max, MemorySwapMax=0"
    fi
    run_scope_note+=")"
else
    run_scope_note="fork-sandbox: no systemd scope for this run ($run_scope_reason)"
fi

user_shell="${SHELL:-/bin/bash}"
# In the foreground the runner holds this terminal, so an interactive shell at
# the end would never hand it back.
if $keep_session && $foreground; then
    echo "Warning: --keep-session does nothing with --foreground; there is" >&2
    echo "no tmux session to keep open." >&2
fi
if $keep_session && ! $foreground; then
    keep_open=1
else
    keep_open=0
fi

started_at="$(date +%s)"

# progress.json's own identity, fixed at launch: label is the branch with a
# leading sandbox/-style prefix (one path segment) stripped, so a status
# line's per-run key matches the short name a human actually typed rather
# than a team- or tool-prefixed branch. ${branch#*/} is a no-op when the
# branch carries no "/" at all. spec is preset_name, which already reads
# back as the pipeline spec string for --pipeline (and for a --preset name
# that fell back to running as one -- see preset_name's own assignment
# above) and as the plain preset name for an ordinary --preset; empty for a
# run launched with neither.
progress_label="${branch#*/}"
progress_spec="$preset_name"
# The orchestrating Claude session's own id, when this run was launched from
# one: recorded into run.env below, and used further down (after run.sh is
# generated) to link this run dir under the by-session index a status line
# reads. Empty when the launching shell carries no such variable -- a plain
# terminal launch, or a harness that does not set it.
launcher_session_id="${CLAUDE_CODE_SESSION_ID:-}"

# A --k8s composed run writes this same local shape too, now: the host run
# dir this builds is also what fork-sandbox-k8s.sh's cmd_submit finalizes
# with --run-dir, and every k8s verb (and fork-sandbox-status.sh, which
# requires version= to accept a run directory at all) needs this file to
# carry both shapes. The two writers coexist by division, not by one
# overwriting the other: cmd_submit APPENDS its own keys (never truncates)
# when --run-dir names an existing run.env, so this block's keys survive
# unharmed, and this block never prints a key cmd_submit owns -- RUNNER,
# BRANCH/PROJECT/OUTBOX_DIR/OUTBOX_MAX_BYTES/REVIEW_LOOP/KEEP/TIMEOUT,
# INPUTS_PUSH_EXPECTED/INPUTS_PUSH_COMPLETE, UPSTREAM/UPSTREAM_REASON
# (upper-case, cmd_resume's own keys), image/image_source, mode (cmd_submit
# computes mode itself as review-only/run), claude_credentials_*,
# session_state/resume_session/session_id, refresh_at/refresh_max/
# refresh_threshold_tokens, or the cost=/model=/outbox_bytes=/
# outbox_max_bytes= quartet the runner rewrites in place post-collect. For
# the three keys both writers would otherwise print -- branch, origin_repo,
# harness/model (the resolved step-1 seat) -- this writer's own value is
# authoritative (the same resolution cmd_submit's own --branch/--harness/
# --model forward from this process) and `run_env_get`'s first-match read
# keeps it, so there is no real divergence to arbitrate. The one exception
# is `network`: a pod's reachability is cluster-enforced regardless of this
# run's own --network knob (see cmd_submit's own comment on that), and
# $network here is that local knob, not "cluster" -- so this writer skips
# the key entirely for a composed k8s run, leaving cmd_submit as its one
# and only writer, rather than printing a second, possibly-disagreeing
# line a first-match reader would never see anyway.
{
    printf 'version=1\n'
    printf 'run_dir=%s\n' "$run_dir"
    printf 'origin_repo=%s\n' "$origin_repo"
    ! $no_repo || printf 'no_repo=true\n'
    printf 'clone_dir=%s\n' "$clone_dir"
    # The run's machine-readable record of where the inbox is, for a reader
    # that has the run.env and should not have to know the layout. The two
    # scripts that touch the inbox deliberately do NOT read this: they build
    # "$run_dir/inbox" from the run dir they validated, which is the same
    # fixed-name discipline resolve_run_file uses, so a rewritten run.env
    # cannot point either of them at another directory.
    printf 'inbox=%s\n' "$inbox_dir"
    printf 'branch=%s\n' "$branch"
    printf 'base_sha=%s\n' "$base_sha"
    printf 'return_base_sha=%s\n' "$return_base_sha"
    printf 'upstream=%s\n' "$upstream"
    printf 'upstream_reason=%s\n' "$upstream_reason"
    printf 'agent_kit=%s\n' "${agent_kit_names[*]}"
    printf 'checkout=%s\n' "$checkout_ref"
    printf 'harness=%s\n' "$record_harness"
    printf 'harness_version=%s\n' "$record_harness_version"
    [[ "$k8s_runner_mode" == true ]] || printf 'network=%s\n' "$network"
    # A composed k8s run has no local runner process to watch: this exec's
    # straight into fork-sandbox-k8s.sh run below with no tmux session and
    # no pid file, so fork-sandbox-status.sh's run_state() would otherwise
    # read "starting" for the run's entire life, and `fork-sandbox stop`
    # would see the same thing forever. $$ here is this very process,
    # which the exec below replaces in place (same pid) and which stays
    # alive, unforked, through cmd_submit, the wait and cmd_collect -- so
    # it is live for exactly as long as "this host's side of the k8s run"
    # is live. Recorded under its own key, never as `pid`: that name is
    # what fork-sandbox-stop.sh's process-tree teardown signals, and this
    # process has no SIGTERM-reachable local work to tear down -- killing
    # it would abandon the pod in the cluster while reporting success.
    # run_state() instead treats this key as a liveness signal without
    # ever handing it to a kill path. k8s_client_pid_start pairs $$'s own
    # fs_proc_start_time with it, taken here, before the exec below, so it
    # is this process's start time, not the replaced image's -- exec keeps
    # the same pid but not a new start time. Readers (fs_k8s_driver_alive)
    # need this to tell a live driver from an unrelated process that later
    # reuses the same pid number in a different pid namespace; see that
    # function's own comment.
    if [[ "$k8s_runner_mode" == true ]]; then
        printf 'k8s_client_pid=%s\n' "$$"
        k8s_client_pid_start="$(fs_proc_start_time "$$")"
        [[ -n "$k8s_client_pid_start" ]] && printf 'k8s_client_pid_start=%s\n' "$k8s_client_pid_start"
    fi
    printf 'model=%s\n' "$record_model"
    printf 'review_model=%s\n' "$review_model"
    printf 'review_harness=%s\n' "$review_harness"
    printf 'review_network=%s\n' "$review_network"
    # Skipped for a composed k8s run for the same reason network= is,
    # just above: this is the tmux session a LOCAL run's own tmux pane
    # would use, computed unconditionally above whether or not one is
    # ever started, and a runner-mode run never starts one -- its own
    # run.env entirely lacks a live local process for a session name to
    # describe. fork-sandbox-k8s.sh's cmd_submit is the one writer of
    # the cluster-side equivalent, k8s_job_name, for that shape.
    [[ "$k8s_runner_mode" == true ]] || printf 'session=%s\n' "$session_name"
    # What the launch-time OOM-resilience decision above came to -- see the
    # scope block near session_name's own assignment for the full story.
    if (( run_scope_available )); then
        printf 'scope=%s\n' "$run_scope_unit"
        [[ -z "$run_memory_max" ]] || printf 'memory_max=%s\n' "$run_memory_max"
    else
        printf 'scope=none\n'
    fi
    printf 'review_loop_cap=%s\n' "$review_loop_cap"
    # The maintainer tier's record of itself: printed only when the loop is
    # on, so a no-maintainer run.env is what it has always been.
    if (( maintainer_loop_cap > 0 )); then
        printf 'maintainer_harness=%s\n' "$maintainer_harness"
        printf 'maintainer_network=%s\n' "$maintainer_network"
        printf 'maintainer_model=%s\n' "$maintainer_model"
        printf 'maintainer_loop=%s\n' "$maintainer_loop_cap"
    fi
    # The preset-only knobs, printed only when set, same convention.
    [[ "$code_repeat" == "1" ]] || printf 'code_repeat=%s\n' "$code_repeat"
    if [[ -n "$fix_harness" ]]; then
        printf 'fix_harness=%s\n' "$fix_harness"
        printf 'fix_network=%s\n' "$fix_network"
        printf 'fix_model=%s\n' "$fix_model"
    fi
    [[ "$fix_repeat" == "1" ]] || printf 'fix_repeat=%s\n' "$fix_repeat"
    if [[ -n "$mntfix_harness" ]]; then
        printf 'maintainer_fix_harness=%s\n' "$mntfix_harness"
        printf 'maintainer_fix_network=%s\n' "$mntfix_network"
        printf 'maintainer_fix_model=%s\n' "$mntfix_model"
    fi
    [[ "$mntfix_repeat" == "1" ]] || printf 'maintainer_fix_repeat=%s\n' "$mntfix_repeat"
    if [[ "$review_only" == true ]]; then
        printf 'mode=review-only\n'
    else
        printf 'mode=run\n'
    fi
    # Which leg writes events.jsonl, for the status script's leg label: a
    # review-only run has no code leg, so its first leg (a review, or the
    # maintainer when impl_seat_is_phantom) takes that file. A composed
    # read-only run's legs all keep files of their own, so none does.
    first_leg_kind=code
    if [[ "$review_only" == true && "$preset_ro_multi" != true ]]; then
        if [[ "$impl_seat_is_phantom" == true ]]; then
            first_leg_kind=maintainer
        else
            first_leg_kind=review
        fi
    fi
    printf 'first_leg_kind=%s\n' "$first_leg_kind"
    printf 'outbox_max_bytes=%s\n' "$outbox_max_bytes"
    printf 'started_at=%s\n' "$started_at"
    # The launching Claude session's id, always printed (never conditional
    # like the maintainer/claude-credentials blocks above) so a reader can
    # tell "no session" from "run.env predates this key" -- see
    # launcher_session_id's own comment above.
    printf 'launcher_session_id=%s\n' "$launcher_session_id"
    # Per-account attribution, printed only when a leg of this run actually
    # reads a Claude credential -- same conditional-key convention as the
    # maintainer block above. Path only, never token material.
    if $has_claude_leg; then
        printf 'claude_credentials_source=%s\n' "${claude_credentials_resolved:-default}"
        printf 'claude_credentials_via=%s\n' "$claude_credentials_via"
    fi
    # The account profile this run was billed under and how it was chosen
    # (flag | session | default | none -- docs/account-profiles.md), always
    # printed so "none" is visible. A name, never token material.
    printf 'account_profile=%s\n' "$account_profile"
    printf 'account_profile_via=%s\n' "$account_profile_via"
} > "$run_dir/run.env"

# Generate the runner instead of building a shell command string. Every value
# below is quoted with printf %q, so nothing in a path, a branch name or a
# handoff document is ever re-parsed as shell syntax.
#
# A function, like fs_compile_run_steps/fs_write_pipeline_json/
# fs_stage_inbox/fs_render_leg_prompts above: the local path calls it after
# setting runner_script_dir="$script_dir" (the one line below this preamble
# prints as run.sh's own script_dir=); a --k8s pod run sets
# runner_script_dir to its staged run dir's own scripts/ before calling it
# instead, so the same ~100-variable emitter writes either preamble. Reads
# the whole of the launcher's resolved state; writes run.sh via the
# redirect at this function's own closing brace.
fs_emit_run_sh_preamble() {
{
    printf '#!/usr/bin/env bash\n'
    printf '# Generated by fork-sandbox.sh. One headless sandboxed agent session.\n'
    printf '# Values are quoted with printf %%q. Do not edit; relaunch instead.\n'
    printf 'set -uo pipefail\n\n'
    # The sandbox selection has to survive the trip into tmux. This launcher
    # asked the backend for its toolchain and baked the answer into
    # sandbox_cmd's binds; claude-sandboxed then resolves the backend AGAIN
    # inside this runner, which tmux starts in the tmux SERVER's environment.
    # A server started at login carries neither variable -- the same hazard
    # the PATH comment below already names -- so the two halves would disagree
    # and one of them would be wrong: an image-mode command line under bwrap
    # (nothing bound, "codex: command not found"), or a host binary bound into
    # a container, which is the exact failure this all exists to prevent.
    # Freeze the values, so both halves resolve the same backend.
    printf 'export FORK_SANDBOX_BACKEND=%q\n' "${FORK_SANDBOX_BACKEND:-bwrap}"
    if [[ -n "${FORK_SANDBOX_CONTAINER_IMAGE:-}" ]]; then
        printf 'export FORK_SANDBOX_CONTAINER_IMAGE=%q\n' "$FORK_SANDBOX_CONTAINER_IMAGE"
    fi
    if [[ -n "${FORK_SANDBOX_CONTAINER_CLI:-}" ]]; then
        printf 'export FORK_SANDBOX_CONTAINER_CLI=%q\n' "$FORK_SANDBOX_CONTAINER_CLI"
    fi
    # agent-sandboxed reads its endpoint config from here, and a pi-local run
    # starts it from this runner.
    if [[ -n "${FORK_SANDBOX_CONFIG_DIR:-}" ]]; then
        printf 'export FORK_SANDBOX_CONFIG_DIR=%q\n' "$FORK_SANDBOX_CONFIG_DIR"
    fi
    printf '\n'
    printf 'run_dir=%q\n' "$run_dir"
    printf 'script_dir=%q\n' "$runner_script_dir"
    # A local run's helpers are looked up by name in places -- the sandbox
    # backend, which a wrapper finds on PATH before it looks beside itself --
    # and the PATH here is whatever the tmux server (or the launching shell)
    # carries, which usually reaches the live checkout through the
    # ~/.claude/scripts farm. Putting the snapshot first makes those lookups
    # land in it. Not for a --k8s pod run, whose scripts/ holds only the
    # four files the pod needs and whose environment is its own.
    if [[ "$k8s_runner_mode" != true ]]; then
        # shellcheck disable=SC2016  # expands in the generated run.sh
        printf 'export PATH="$script_dir:$PATH"\n'
    fi
    printf 'clone_dir=%q\n' "$clone_dir"
    # Empty for a fresh clone under run_dir, which nothing else can ever
    # reach and so needs no lock. Non-empty for a --clone-dir workspace: the
    # launcher held this same path locked while it set up the workspace, but
    # released it before starting this runner (see fs_lock_clone_dir's
    # caller above), so the runner reacquires it itself, right below, as the
    # first thing it does -- see the comment there for why the lock cannot
    # simply be handed down from the launcher.
    printf 'clone_lock_path=%q\n' "${clone_dir_flag:+$clone_dir/.git/fork-sandbox-lock}"
    printf 'origin_repo=%q\n' "$origin_repo"
    # Emitted only for --no-repo, so every other run.sh is byte-for-byte what
    # it was; the runner reads it as ${no_repo:-0}.
    ! $no_repo || printf 'no_repo=1\n'
    # The two seams a --k8s pod run flips: a composed run routed through
    # this same function with k8s_runner_mode=true sets both to the pod
    # shape (fetch_back=0: the pod's run.sh has no origin repo of its own
    # to cross into, the k8s client does that transfer separately after
    # this runner exits; runner_in_sandbox=1: the pod leg already ran
    # unconfined relative to the clone, so the uncommitted-work check
    # runs directly against it instead of through a sandbox backend that
    # does not exist there). A local run is the "else" of both -- the
    # work crosses back into origin_repo (fetch_back=1) and the
    # uncommitted-work check runs through the sandbox backend, not
    # directly against the clone (runner_in_sandbox=0). See
    # fork-sandbox-runner.sh's own comments at each site.
    if [[ "$k8s_runner_mode" == true ]]; then
        printf 'fetch_back=0\n'
        printf 'runner_in_sandbox=1\n'
    else
        printf 'fetch_back=1\n'
        printf 'runner_in_sandbox=0\n'
    fi
    printf 'branch=%q\n' "$branch"
    printf 'base_sha=%q\n' "$base_sha"
    printf 'return_base_sha=%q\n' "$return_base_sha"
    printf 'cover_only_start=%q\n' "$cover_only_start"
    printf 'upstream=%q\n' "$upstream"
    printf 'upstream_reason=%q\n' "$upstream_reason"
    printf 'agent_kit=%q\n' "${agent_kit_names[*]}"
    printf 'handoff=%q\n' "$handoff_copy"
    # A composed pipeline's run under --k8s still carries $harness/$model/
    # $run_formatter/$usage_source/$harness_version/$harness_env_file/
    # $pi_session_dir at their phantom "impl"-seat values here (k8s mode
    # defaults $harness to "pi" when no --harness was given, which a
    # composed preset never does -- see the k8s-mode default near the top
    # of this file): the SAME phantom-seat gap record_harness/record_model
    # above already correct for run.env, but these feed the runner's own
    # retry eligibility (fs_run_claude_leg_with_retry compares $harness to
    # "claude"), and its cost/usage readers ($formatter/$usage_source), for
    # the coding leg's first pass -- a real claude coding leg running on
    # --k8s would otherwise lose its transient-error retries and have its
    # cost and usage go unrecorded, since the phantom seat is forced to
    # "pi". The seat found below is already resolved above, by the
    # composed seat-resolution loop (and, for its own pi_session_dir, by
    # the per-step sandbox-cmd loop) by the time k8s_runner_mode is known
    # true here. Local composed runs are untouched -- $harness there
    # defaults to "claude" rather than being forced, so this gap is
    # pre-existing there; only the --k8s path is fixed here.
    preamble_harness="$harness"
    preamble_model="$model"
    preamble_harness_version="$harness_version"
    preamble_harness_env_file="$harness_env_file"
    preamble_run_formatter="$run_formatter"
    preamble_usage_source="$usage_source"
    preamble_pi_session_dir="$pi_session_dir"
    preamble_pi_run_session_dir="$pi_run_session_dir"
    # s<K>_* are written through the seat loop's namerefs, which shellcheck
    # cannot see -- same false positive record_harness's own block above
    # already carries.
    # shellcheck disable=SC2154
    if [[ "$k8s_runner_mode" == true ]]; then
        # Step 1 is not always the coding leg: a plan step, when the
        # preset has one, always comes before the first code step
        # (docs/presets.md), so a plan-first preset's s1_* is the plan
        # leg's resolution, not the coding leg's. fork-sandbox-runner.sh
        # keys its own retry/cost/usage accounting on the first step
        # whose kind is "code" (its "first code step" scan), so the
        # preamble has to key on that same seat, not bare step 1, or a
        # plan-first preset loses exactly the retry/cost/usage accounting
        # this block exists to restore. Falls back to seat 1 when no step
        # is a code step at all (a composed read-only pipeline): no leg
        # here is "the" coding leg either way, so this matches the
        # pre-existing (unfixed, out of scope) behaviour for that shape.
        k8s_impl_seat=1
        for ((k8s_impl_seat_k = 1; k8s_impl_seat_k <= preset_step_count; k8s_impl_seat_k++)); do
            if [[ "${preset_step_action[$k8s_impl_seat_k]}" == code ]]; then
                k8s_impl_seat="$k8s_impl_seat_k"
                break
            fi
        done
        k8s_impl_harness_var="s${k8s_impl_seat}_harness"
        k8s_impl_model_var="s${k8s_impl_seat}_model"
        k8s_impl_harness_version_var="s${k8s_impl_seat}_harness_version"
        k8s_impl_harness_env_file_var="s${k8s_impl_seat}_harness_env_file"
        k8s_impl_run_formatter_var="s${k8s_impl_seat}_run_formatter"
        k8s_impl_usage_source_var="s${k8s_impl_seat}_usage_source"
        k8s_impl_pi_session_dir_var="s${k8s_impl_seat}_pi_session_dir"
        preamble_harness="${!k8s_impl_harness_var}"
        [[ "$preamble_harness" == "pi-local" ]] && preamble_harness="pi"
        preamble_model="${!k8s_impl_model_var}"
        preamble_harness_version="${!k8s_impl_harness_version_var}"
        preamble_harness_env_file="${!k8s_impl_harness_env_file_var}"
        preamble_run_formatter="${!k8s_impl_run_formatter_var}"
        preamble_usage_source="${!k8s_impl_usage_source_var}"
        preamble_pi_session_dir="${!k8s_impl_pi_session_dir_var}"
        preamble_pi_run_session_dir="${!k8s_impl_pi_session_dir_var}"
    fi
    printf 'formatter=%q\n' "$preamble_run_formatter"
    printf 'harness=%q\n' "$preamble_harness"
    printf 'harness_version=%q\n' "$preamble_harness_version"
    printf 'network=%q\n' "$network"
    # The endpoint record: --model-endpoint's URL (empty without it, when the
    # runner reads the one agent-sandboxed reports instead), and whether
    # every seat is sealed pi, which is the only shape that records one.
    printf 'model_endpoint=%q\n' "$model_endpoint"
    printf 'all_seats_sealed_pi=%q\n' "$([[ "$all_seats_sealed_pi" == true ]] && echo 1 || echo 0)"
    printf 'usage_source=%q\n' "$preamble_usage_source"
    printf 'harness_env_file=%q\n' "$preamble_harness_env_file"
    printf 'codex_auth_src=%q\n' "${codex_auth_src:-}"
    printf 'codex_auth_dirs=('
    if [[ "${#codex_auth_dirs[@]}" -gt 0 ]]; then
        printf '%q ' "${codex_auth_dirs[@]}"
    fi
    printf ')\n'
    # The agy key proxy: PATHS only. The key stays in agy.env, which the
    # proxy reads itself; nothing secret is ever written into run.sh.
    printf 'agy_proxy_dir=%q\n' "${agy_proxy_dir:-}"
    printf 'agy_proxy_sock=%q\n' "${agy_proxy_sock:-}"
    printf 'agy_env_src=%q\n' "${agy_env_src:-}"
    # The end-of-run uncommitted-work check (below, in fork-sandbox-runner.sh)
    # runs its own one-off backend invocation rather than reusing
    # sandbox_cmd -- it needs no harness binds, only the clone itself -- but
    # a --shared clone (fs_make_clone) still reads its history through
    # these object stores via .git/objects/info/alternates, so it needs the
    # same --bind-ro binds fs_build_sandbox_cmd spliced into sandbox_cmd
    # above, or git sees no objects at all inside the sandbox. Serialized
    # here the same %q-per-element way the other launcher-computed arrays
    # above are, since the check itself runs in the runner, not here.
    printf 'fs_alternates=('
    if [[ "${#FS_ALTERNATES[@]}" -gt 0 ]]; then
        printf '%q ' "${FS_ALTERNATES[@]}"
    fi
    printf ')\n'
    printf 'model=%q\n' "$preamble_model"
    printf 'review_model=%q\n' "$review_model"
    printf 'review_harness=%q\n' "$review_harness"
    printf 'review_network=%q\n' "$review_network"
    # run_leg needs this to know whether a review leg's own Stop-hook
    # invariant holds for fs_archive_inbox -- see review_preamble_harness's
    # own definition above, beside the review preamble, for why it is not
    # simply "$review_harness": with no --review-harness that is empty, and
    # a review leg then runs on the implement harness instead.
    printf 'review_preamble_harness=%q\n' "$review_preamble_harness"
    # The review leg's own accounting state, so run_leg can read a leg's
    # session dir, usage reader, formatter and credential file without
    # knowing whether --review-harness was given -- see the "rev_*"
    # fallback set above, right beside review_sandbox_cmd, for the case
    # where it was not.
    printf 'rev_usage_source=%q\n' "$rev_usage_source"
    printf 'rev_formatter=%q\n' "$rev_run_formatter"
    printf 'rev_harness_version=%q\n' "$rev_harness_version"
    printf 'rev_harness_env_file=%q\n' "$rev_harness_env_file"
    printf 'started_at=%q\n' "$started_at"
    printf 'pi_session_dir=%q\n' "$preamble_pi_session_dir"
    # Where the CODING leg's own accounting reads from -- see where it is
    # set, beside impl_sandbox_cmd/cont_sandbox_cmd, for why this can differ
    # from pi_session_dir itself.
    printf 'pi_run_session_dir=%q\n' "$preamble_pi_run_session_dir"
    # Empty unless --session-state was given; the runner reads it at the end
    # to name this run's session_id in summary.json.
    printf 'session_state=%q\n' "$session_state"
    # Empty unless --resume-session was given. The runner's codex
    # retry-as-fresh check (beside impl_sandbox_cmd's invocation) reads this
    # to know a resume was actually attempted -- without it, referencing
    # $resume_session there would be an unbound-variable error under this
    # script's own set -u.
    printf 'resume_session=%q\n' "$resume_session"
    # Empty unless --session-id was given (harnesses with FS_HARNESS_ID_MODE
    # "given", i.e. pi): the runner echoes it back as-is into
    # summary.json's session_id, since there is nothing to discover.
    printf 'session_id_given=%q\n' "$session_id_arg"
    printf 'rev_pi_session_dir=%q\n' "$rev_pi_session_dir"
    printf 'review_loop_cap=%q\n' "$review_loop_cap"
    # Every maintainer-tier variable the runner reads is emitted only when
    # the loop is on, so a no-maintainer run.sh stays byte-identical to one
    # built before the tier existed. run_leg and the walker below guard
    # their references to match: kind "maintainer" is only ever walked when
    # this block emitted its state, since the run_step_* compile point
    # (above) only adds a legacy maintainer step when ${maintainer_loop_cap:-0}
    # is non-zero.
    if (( maintainer_loop_cap > 0 )); then
        printf 'maintainer_loop_cap=%q\n' "$maintainer_loop_cap"
        printf 'maintainer_harness=%q\n' "$maintainer_harness"
        printf 'maintainer_network=%q\n' "$maintainer_network"
        printf 'maintainer_model=%q\n' "$maintainer_model"
        # Same split as review_preamble_harness above, for the maintainer leg:
        # the harness that actually runs it, for fs_archive_inbox.
        printf 'maintainer_preamble_harness=%q\n' "$maintainer_preamble_harness"
        # The maintainer leg's own accounting state -- the "mnt_*" values,
        # which fall back to the implement ones without --maintainer-harness,
        # set beside maintainer_sandbox_cmd above.
        printf 'mnt_pi_session_dir=%q\n' "$mnt_pi_session_dir"
        printf 'mnt_usage_source=%q\n' "$mnt_usage_source"
        printf 'mnt_formatter=%q\n' "$mnt_run_formatter"
        printf 'mnt_harness_version=%q\n' "$mnt_harness_version"
        printf 'mnt_harness_env_file=%q\n' "$mnt_harness_env_file"
        printf 'maintainer_prompt=%q\n' "$maintainer_prompt"
        printf 'maintainer_verdict_file=%q\n' "$maintainer_verdict_file"
    fi
    # Mirrors the build above: emitted only when this run's last pipeline
    # step is a maintain step.
    if [[ "$history_owner" == maintainer ]]; then
        printf 'tidy_prompt=%q\n' "$tidy_prompt"
    fi
    # The preset-only pipeline knobs, emitted only when set so a run without
    # them stays byte-identical to one built before they existed. run_leg and
    # the walker below guard every read with ${...:-} defaults to match.
    [[ "$code_repeat" == "1" ]] || printf 'code_repeat=%q\n' "$code_repeat"
    [[ "$fix_repeat" == "1" ]] || printf 'fix_repeat=%q\n' "$fix_repeat"
    [[ "$mntfix_repeat" == "1" ]] || printf 'mntfix_repeat=%q\n' "$mntfix_repeat"
    # The "fxr_*"/"fxm_*" values were written by fs_resolve_harness and
    # fs_build_sandbox_cmd through namerefs shellcheck cannot see through --
    # the same false positive as every prefixed output of those functions.
    # shellcheck disable=SC2154
    if [[ -n "$fix_harness" ]]; then
        printf 'fix_harness=%q\n' "$fix_harness"
        printf 'fix_network=%q\n' "$fix_network"
        printf 'fix_model=%q\n' "$fix_model"
        printf 'fxr_pi_session_dir=%q\n' "$fxr_pi_session_dir"
        printf 'fxr_usage_source=%q\n' "$fxr_usage_source"
        printf 'fxr_formatter=%q\n' "$fxr_run_formatter"
        printf 'fxr_fix_prompt_header=%q\n' "$fxr_fix_prompt_header"
        # The fix seat's own credential-file path, same field the rev_/mnt_
        # blocks carry -- read at run.sh's runtime by the generic codex
        # credential writer beside the trap, below.
        printf 'fxr_harness_env_file=%q\n' "$fxr_harness_env_file"
    fi
    # shellcheck disable=SC2154
    if [[ -n "$mntfix_harness" ]]; then
        printf 'mntfix_harness=%q\n' "$mntfix_harness"
        printf 'mntfix_network=%q\n' "$mntfix_network"
        printf 'mntfix_model=%q\n' "$mntfix_model"
        printf 'fxm_pi_session_dir=%q\n' "$fxm_pi_session_dir"
        printf 'fxm_usage_source=%q\n' "$fxm_usage_source"
        printf 'fxm_formatter=%q\n' "$fxm_run_formatter"
        printf 'fxm_fix_prompt_header=%q\n' "$fxm_fix_prompt_header"
        printf 'fxm_harness_env_file=%q\n' "$fxm_harness_env_file"
    fi
    # A composed (non-legacy-shaped) preset's per-step accounting state, the
    # same six fields the "rev_*"/"mnt_*"/"fxr_*"/"fxm_*" blocks above supply
    # for their fixed tiers -- the only fields run_leg's kind-branch actually
    # reads (pi_session_dir, usage_source, formatter, harness_version,
    # harness_env_file, and harness itself in place of a "preamble" fallback,
    # which no composed step needs: every composed step's harness comes
    # straight from the parser, never a --review-harness-style fallback --
    # see the seat-resolution loop's "s<K>_*"/"s<K>fix_*" writes for where
    # these values were actually resolved). Unlike the fixed fxr_*/fxm_*
    # blocks above, there is no "was a fix seat given" guard on the fix half:
    # the parser always resolves an effective fix agent for every
    # review/maintain step, so "s<K>fix_*" is never empty the way
    # "fix_harness"/"mntfix_harness" can be.
    if [[ "$preset_is_legacy_shaped" != true ]]; then
        for ((preset_k = 1; preset_k <= preset_step_count; preset_k++)); do
            preset_k_var="s${preset_k}_usage_source"
            printf 's%d_usage_source=%q\n' "$preset_k" "${!preset_k_var}"
            preset_k_var="s${preset_k}_run_formatter"
            printf 's%d_formatter=%q\n' "$preset_k" "${!preset_k_var}"
            preset_k_var="s${preset_k}_harness_version"
            printf 's%d_harness_version=%q\n' "$preset_k" "${!preset_k_var}"
            preset_k_var="s${preset_k}_harness_env_file"
            printf 's%d_harness_env_file=%q\n' "$preset_k" "${!preset_k_var}"
            preset_k_var="s${preset_k}_pi_session_dir"
            printf 's%d_pi_session_dir=%q\n' "$preset_k" "${!preset_k_var}"
            preset_k_var="s${preset_k}_harness"
            printf 's%d_harness=%q\n' "$preset_k" "${!preset_k_var}"
            preset_k_var="s${preset_k}_model"
            printf 's%d_model=%q\n' "$preset_k" "${!preset_k_var}"
            if [[ "${preset_step_action[$preset_k]}" != code \
                && "${preset_step_action[$preset_k]}" != plan \
                && "$preset_ro_multi" != true ]]; then
                preset_k_var="s${preset_k}fix_usage_source"
                printf 's%dfix_usage_source=%q\n' "$preset_k" "${!preset_k_var}"
                preset_k_var="s${preset_k}fix_run_formatter"
                printf 's%dfix_formatter=%q\n' "$preset_k" "${!preset_k_var}"
                preset_k_var="s${preset_k}fix_harness_version"
                printf 's%dfix_harness_version=%q\n' "$preset_k" "${!preset_k_var}"
                preset_k_var="s${preset_k}fix_harness_env_file"
                printf 's%dfix_harness_env_file=%q\n' "$preset_k" "${!preset_k_var}"
                preset_k_var="s${preset_k}fix_pi_session_dir"
                printf 's%dfix_pi_session_dir=%q\n' "$preset_k" "${!preset_k_var}"
                preset_k_var="s${preset_k}fix_harness"
                printf 's%dfix_harness=%q\n' "$preset_k" "${!preset_k_var}"
                preset_k_var="s${preset_k}fix_model"
                printf 's%dfix_model=%q\n' "$preset_k" "${!preset_k_var}"
                preset_k_var="s${preset_k}fix_prompt_header"
                printf 's%dfix_prompt_header=%q\n' "$preset_k" "${!preset_k_var}"
                printf 's%dfix_repeat=%q\n' "$preset_k" "${preset_step_fix_repeat[$preset_k]}"
            fi
            if [[ "${preset_step_action[$preset_k]}" == maintain ]]; then
                preset_k_var="s${preset_k}_prompt_inner_review"
                printf 's%d_prompt_inner_review=%q\n' "$preset_k" "${!preset_k_var}"
            fi
            if [[ "$history_owner" == maintainer ]] && (( preset_k == preset_step_count )); then
                preset_k_var="s${preset_k}_tidy_prompt"
                printf 's%d_tidy_prompt=%q\n' "$preset_k" "${!preset_k_var}"
            fi
        done
    fi
    # Per-account attribution, for summary.json's own claude_credentials_*
    # pair below -- always printed (unlike run.env's conditional-key
    # convention above) with an empty-string sentinel for "no claude leg",
    # the same optional-pair shape session_state/session_id already use, so
    # a value read under this script's own `set -u` is never unbound.
    if $has_claude_leg; then
        printf 'claude_credentials_source=%q\n' "${claude_credentials_resolved:-default}"
        printf 'claude_credentials_via=%q\n' "$claude_credentials_via"
    else
        printf 'claude_credentials_source=%q\n' ""
        printf 'claude_credentials_via=%q\n' ""
    fi
    printf 'account_profile=%q\n' "$account_profile"
    printf 'account_profile_via=%q\n' "$account_profile_via"
    printf 'mode=%q\n' "$mode"
    printf 'review_prompt=%q\n' "$review_prompt"
    printf 'fix_prompt_header=%q\n' "$fix_prompt_header"
    printf 'review_verdict_file=%q\n' "$review_verdict_file"
    printf 'refresh_enabled=%q\n' "$refresh_enabled"
    # refresh_at (not just refresh_max/refresh_context_window, already
    # below): fs_refresh_window_for_model needs the resolved fraction/token
    # count itself to size each OTHER refresh-eligible leg's own chain
    # against ITS model's window, not the run's.
    printf 'refresh_at=%q\n' "$refresh_at"
    printf 'refresh_max=%q\n' "$refresh_max"
    printf 'refresh_context_window=%q\n' "$refresh_context_window"
    printf 'refresh_config=%q\n' "$refresh_config"
    printf 'outbox_dir=%q\n' "$outbox_dir"
    printf 'outbox_max_bytes=%q\n' "$outbox_max_bytes"
    printf 'continuation_prompt_header=%q\n' "$continuation_prompt_header"
    printf 'handoff_original=%q\n' "$handoff_original"
    printf 'plan_file=%q\n' "$plan_file"
    printf 'brief_warning=%q\n' "$brief_warning"
    printf 'run_scope_note=%q\n' "$run_scope_note"
    printf 'user_shell=%q\n' "$user_shell"
    printf 'keep_open=%q\n' "$keep_open"
    printf 'services_enabled=%q\n' "$services_enabled"
    $require_services && printf 'require_services=true\n'
    printf 'services_script=%q\n' "$services_script"
    printf 'sockets_dir=%q\n' "$sockets_dir"
    printf 'services_project=%q\n' "$services_project"
    # The hook's --services-env values live here, in the run dir the sandbox
    # never sees; the runner hands them to the hook alone.
    printf 'services_env=('
    if (( ${#services_env[@]} )); then
        printf '%q ' "${services_env[@]}"
    fi
    printf ')\n'
    printf 'run_log_bin=%q\n' "$run_log_bin"
    # GNU coreutils' timeout, under whatever name this machine has for it. The
    # services teardown below is an EXIT trap around a docker daemon that can
    # wedge, so the bound matters -- and macOS has no `timeout` at all, where
    # a bare call would fail into the `|| true` and leak the compose stack
    # silently, which is the one outcome the trap exists to prevent.
    printf 'FS_TIMEOUT=%q\n' "$FS_TIMEOUT"
    # The tidy-history leg's own wall-clock limit (--tidy-timeout, default
    # FS_TIDY_TIMEOUT_SECS) -- emitted only when this run's last pipeline
    # step is a maintain step (history_owner, the same gate tidy_sandbox_cmd
    # itself is built under above): a pipeline that can never reach a tidy
    # leg must leave no tidy trace in run.sh, same as it leaves none in
    # tidy.json/summary.json.
    if [[ "$history_owner" == maintainer ]]; then
        printf 'tidy_timeout_secs=%q\n' "$tidy_timeout_secs"
    fi
    # The finalize step (--finalize-script): emitted only when the run has
    # one, so a run without it leaves no trace in run.sh. The timeout's env
    # override is a test hook, not a flag (the FS_LEG_RETRY_DELAYS
    # precedent below).
    if [[ -n "$finalize_script_file" ]]; then
        printf 'finalize_script=%q\n' "$run_dir/finalize.sh"
        printf 'finalize_floor=%q\n' "$finalize_floor"
        printf 'finalize_timeout_secs=%q\n' \
            "${FORK_SANDBOX_FINALIZE_TIMEOUT_SECS:-$FS_FINALIZE_TIMEOUT_SECS}"
    fi
    # A claude leg that fails on an auth or transient provider error (a
    # revoked OAuth token, an overloaded model) is retried fresh, at most
    # once per delay listed here -- see fs_run_claude_leg_with_retry in the
    # runner below. A test hook, not a flag: the suite sets
    # FS_LEG_RETRY_DELAYS="0 0" so a retry test finishes in milliseconds
    # rather than the real 30s/120s backoff.
    printf 'FS_LEG_RETRY_DELAYS=%q\n' "${FS_LEG_RETRY_DELAYS:-30 120}"
    printf 'sandbox_cmd=('
    printf '%q ' "${sandbox_cmd[@]}"
    printf ')\n'
    # The coding legs' own argvs, emitted only when they differ from
    # sandbox_cmd at all -- i.e. on a --session-state run -- the same
    # discipline the maintainer arrays below follow, so a run without the
    # flag carries no state for it. The runner defaults both to sandbox_cmd
    # when they are absent.
    if [[ -n "$session_state" ]]; then
        printf 'impl_sandbox_cmd=('
        printf '%q ' "${impl_sandbox_cmd[@]}"
        printf ')\n'
        printf 'cont_sandbox_cmd=('
        printf '%q ' "${cont_sandbox_cmd[@]}"
        printf ')\n'
    fi
    printf 'review_sandbox_cmd=('
    printf '%q ' "${review_sandbox_cmd[@]}"
    printf ')\n'
    # Survives the cap-scalar retirement, same reason as the earlier reads:
    # maintainer_sandbox_cmd only exists for the fixed legacy maintainer
    # seat, so this stays a legacy-only emission rather than a
    # run_step_kind scan a composed maintainer step (its own
    # "s<K>_sandbox_cmd") would also match.
    if (( maintainer_loop_cap > 0 )); then
        printf 'maintainer_sandbox_cmd=('
        printf '%q ' "${maintainer_sandbox_cmd[@]}"
        printf ')\n'
    fi
    # Mirrors the build above: emitted only when this run's last pipeline
    # step is a maintain step, same single source of truth (history_owner).
    if [[ "$history_owner" == maintainer ]]; then
        printf 'tidy_sandbox_cmd=('
        printf '%q ' "${tidy_sandbox_cmd[@]}"
        printf ')\n'
    fi
    # Both arrays were populated by fs_build_sandbox_cmd's out-nameref --
    # the same false positive as sandbox_cmd's own emission above.
    # shellcheck disable=SC2154
    if [[ -n "$fix_harness" ]]; then
        printf 'fix_sandbox_cmd=('
        printf '%q ' "${fix_sandbox_cmd[@]}"
        printf ')\n'
    fi
    # shellcheck disable=SC2154
    if [[ -n "$mntfix_harness" ]]; then
        printf 'mntfix_sandbox_cmd=('
        printf '%q ' "${mntfix_sandbox_cmd[@]}"
        printf ')\n'
    fi
    # The composed-step counterpart to sandbox_cmd/review_sandbox_cmd/... above
    # -- one array literal per step (plus its fix seat, for review/maintain
    # steps), populated in-memory by the "fs_build_sandbox_cmd s<K> ..." loop
    # above (see its own comment for why it could not run any earlier than
    # here) and serialized into run.sh's own text the same %q-per-element way
    # sandbox_cmd's is, just above. declare -n is used rather than "${!name}"
    # because that indirection only reads a scalar; a runtime-built array name
    # needs a real nameref to expand its elements.
    if [[ "$preset_is_legacy_shaped" != true ]]; then
        for ((preset_k = 1; preset_k <= preset_step_count; preset_k++)); do
            declare -n preset_k_cmd_ref="s${preset_k}_sandbox_cmd"
            printf 's%d_sandbox_cmd=(' "$preset_k"
            printf '%q ' "${preset_k_cmd_ref[@]}"
            printf ')\n'
            # Only the pipeline's own first code step gets these, and only
            # on a --session-state run -- see the "s<K>_*"/
            # fs_build_sandbox_cmd loop above, where they are built in
            # "resume"/"state" mode. Every other step never has same-named
            # arrays to read here.
            if [[ -n "$session_state" && "$preset_k" == "$preset_session_step_idx" ]]; then
                declare -n preset_k_cmd_ref="s${preset_k}resume_sandbox_cmd"
                printf 's%dresume_sandbox_cmd=(' "$preset_k"
                printf '%q ' "${preset_k_cmd_ref[@]}"
                printf ')\n'
                declare -n preset_k_cmd_ref="s${preset_k}cont_sandbox_cmd"
                printf 's%dcont_sandbox_cmd=(' "$preset_k"
                printf '%q ' "${preset_k_cmd_ref[@]}"
                printf ')\n'
            fi
            if [[ "${preset_step_action[$preset_k]}" != code \
                && "${preset_step_action[$preset_k]}" != plan \
                && "$preset_ro_multi" != true ]]; then
                declare -n preset_k_cmd_ref="s${preset_k}fix_sandbox_cmd"
                printf 's%dfix_sandbox_cmd=(' "$preset_k"
                printf '%q ' "${preset_k_cmd_ref[@]}"
                printf ')\n'
            fi
            if [[ "$history_owner" == maintainer ]] && (( preset_k == preset_step_count )); then
                declare -n preset_k_cmd_ref="s${preset_k}tidy_sandbox_cmd"
                printf 's%dtidy_sandbox_cmd=(' "$preset_k"
                printf '%q ' "${preset_k_cmd_ref[@]}"
                printf ')\n'
            fi
        done
        unset -n preset_k_cmd_ref
        printf 'composed_pipeline=%q\n' 1
    else
        printf 'composed_pipeline=%q\n' 0
    fi
    printf 'ro_multi=%q\n' "$([[ "$preset_ro_multi" == true ]] && echo 1 || echo 0)"
    printf 'run_step_count=%q\n' "$run_step_count"
    # These arrays are deliberately 1-indexed.  Expanding values alone
    # would rebuild them from index zero in run.sh.  Serialized
    # unconditionally -- both composed and legacy-translated runs walk
    # run_step_* at runtime; only the s<K>_sandbox_cmd/s<K>fix_sandbox_cmd
    # array literals above stay composed-only, since legacy steps use the
    # fixed sandbox_cmd/review_sandbox_cmd/maintainer_sandbox_cmd/
    # fix_sandbox_cmd/mntfix_sandbox_cmd names instead.
    for preset_k in kind idx cap prompt; do
        printf 'run_step_%s=(' "$preset_k"
        for ((preset_j = 1; preset_j <= run_step_count; preset_j++)); do
            case "$preset_k" in
            kind) printf '[%d]=%q ' "$preset_j" "${run_step_kind[$preset_j]}" ;;
            idx) printf '[%d]=%q ' "$preset_j" "${run_step_idx[$preset_j]}" ;;
            cap) printf '[%d]=%q ' "$preset_j" "${run_step_cap[$preset_j]}" ;;
            prompt) printf '[%d]=%q ' "$preset_j" "${run_step_prompt[$preset_j]}" ;;
            esac
        done
        printf ')\n'
    done
    # progress.json's own fixed-at-launch identity -- see progress_label/
    # progress_spec's own comment above, beside where they are computed.
    printf 'progress_label=%q\n' "$progress_label"
    printf 'progress_spec=%q\n' "$progress_spec"
    printf '\n'
    cat -- "$runner_script_src"
} > "$run_dir/run.sh"
}
# runner_script_dir was already set, early, beside run_dir itself -- see
# that comment for why fs_build_sandbox_cmd's pod branch needs it set
# long before this point.
fs_emit_run_sh_preamble
chmod +x "$run_dir/run.sh"

# The per-session index a status line reads to find every run this Claude
# session launched: <by-session-root>/<session-id>/<run-dir-basename> ->
# run_dir. launcher_session_id (recorded into run.env above) is not
# validated by whoever set CLAUDE_CODE_SESSION_ID, so it is checked again
# here against the one shape this path may safely take -- a single path
# component, never empty, "." or ".." and never carrying a "/" -- before it
# is allowed anywhere near a path. FORK_SANDBOX_BY_SESSION_DIR overrides the
# root so a test never touches the real one. No pruning of old links: a
# session that never relaunches simply leaves its index directory as is.
# Failing to create the link is a warning, never a launch failure -- nothing
# about the run itself depends on it existing.
#
# Included for a composed k8s run too, now that run_dir carries a real
# run.env (see that write above): progress.json does not exist yet at
# launch (the pod writes it, and nothing pulls it back until collect), so
# print_progress_view reads "?" for this run until then -- the same
# "linked but no progress.json yet" case a slow-starting local run already
# prints, not a new state.
if [[ -n "$launcher_session_id" ]]; then
    by_session_root="${FORK_SANDBOX_BY_SESSION_DIR:-$FS_SCRATCH_ROOT/forks/by-session}"
    if [[ "$launcher_session_id" =~ ^[A-Za-z0-9._-]+$ \
        && "$launcher_session_id" != "." && "$launcher_session_id" != ".." ]]; then
        if mkdir -p "$by_session_root/$launcher_session_id" 2>/dev/null; then
            if ! ln -s "$run_dir" \
                "$by_session_root/$launcher_session_id/$(basename "$run_dir")" 2>/dev/null; then
                echo "Warning: could not link this run under $by_session_root/$launcher_session_id" >&2
            fi
        else
            echo "Warning: could not create $by_session_root/$launcher_session_id" >&2
        fi
    else
        echo "Warning: CLAUDE_CODE_SESSION_ID '$launcher_session_id' is not a safe" >&2
        echo "single path component; skipping the by-session link." >&2
    fi
fi

# The launcher's own hold on the workspace lock ends here: everything that
# touches this workspace's git state or provisions it happens above, and
# the runner about to start is what needs to hold the lock for the rest of
# the run's life, not this process. Releasing it here rather than letting
# it ride into `tmux new-session -d` (or an --foreground exec) is what
# keeps it out of tmux's server and the harness -- neither is meant to hold
# it, and both have wedged or dropped it when they did (see the comment
# above fs_lock_clone_dir's launcher-side call). The runner reacquires it
# itself, fresh, as its first action -- see clone_lock_path in
# fork-sandbox-runner.sh.
if [[ -n "$clone_lock_fd" ]]; then
    flock -u "$clone_lock_fd" 2>/dev/null || true
    { exec {clone_lock_fd}>&-; } 2>/dev/null || true
fi

# A composed (runner-mode) run never reaches tmux or a local exec of
# run.sh at all: the host's job here is building the run
# directory this far, nothing else -- fork-sandbox-k8s.sh run --run-dir
# is what actually executes it, in the pod, which is this process's own
# last act too, exactly like the legacy --k8s exec far above. The
# forwarded-flag set below is the subset that still means something in
# runner mode: --review-loop/--review-model/--pi-args/--refresh-* either
# render a second copy of something the pod's own preamble already
# rendered, or name a shape the coherence block above already refused
# against any composed preset.
#
# --session-state/--resume-session/--session-id are NOT in that redundant
# set, even though the preamble also bakes session_state/resume_session
# in (as plain strings, for fork-sandbox-runner.sh's own per-leg wiring):
# cmd_submit's own handling of these three flags does something the
# preamble cannot -- tars up the HOST's --session-state directory and
# pushes it into the pod's /work/session-store before the pod's first
# leg ever runs (fs_run_leg_split then reads that same host-pushed
# directory live), records session_state in run.env so a later `collect`
# pulls the pod's own updated store back out to the SAME host directory,
# and resolves --resume-session into the discovered id cmd_submit's own
# validation call needs to see. None of that is the preamble's job, so
# dropping these here would silently turn --session-state into a build-
# time-only flag for every composed --k8s run: the pod-side wiring this
# round added would have nothing to seed from, and nothing it writes
# would ever reach the host.
if [[ "$k8s_runner_mode" == true ]]; then
    k8s_argv=(run --run-dir "$run_dir")
    [[ -n "$k8s_timeout" ]] && k8s_argv+=(--timeout "$k8s_timeout")
    [[ "$k8s_keep" == true ]] && k8s_argv+=(--keep)
    [[ -n "$k8s_endpoint" ]] && k8s_argv+=(--endpoint "$k8s_endpoint")
    [[ -n "$k8s_image" ]] && k8s_argv+=(--image "$k8s_image")
    [[ -n "$k8s_outbox_dir" ]] && k8s_argv+=(--outbox-dir "$k8s_outbox_dir")
    [[ -n "$checkout_ref" ]] && k8s_argv+=(--checkout "$checkout_ref")
    # fork-sandbox-k8s.sh's own cmd_submit has its own $allow_existing_
    # branch, read from this same flag on ITS OWN argv (k8s_argv here),
    # never inherited from this process's -- so --base's fast-forward
    # (fs_resume_main's own --branch/--checkout/--allow-existing-branch
    # trio, forwarded here like any other flag through $checkout_ref
    # just above and $branch below) needs this forwarded too, or
    # cmd_submit's own fs_check_branch_free refuses the reused branch
    # name outright, on every composed run, --resume or not.
    $allow_existing_branch && k8s_argv+=(--allow-existing-branch)
    # cmd_submit decides on the per-run service sidecars from its own
    # argv, so a postmaster seat's --no-services has to ride along here
    # exactly as the legacy dispatch above forwards it.
    $no_services && k8s_argv+=(--no-services)
    [[ -n "$services_trust_ref" ]] && k8s_argv+=(--services-trust-ref "$services_trust_ref")
    [[ -n "$outbox_max_arg" ]] && k8s_argv+=(--outbox-max "$outbox_max_arg")
    [[ -n "$context_ro" ]] && k8s_argv+=(--context-ro "$context_ro")
    [[ -n "$context_secret" ]] && k8s_argv+=(--context-secret "$context_secret")
    [[ -n "$attach_dir" ]] && k8s_argv+=(--attach-dir "$attach_dir")
    [[ -n "$thread_dir" ]] && k8s_argv+=(--thread-dir "$thread_dir")
    [[ -n "$task_meta" ]] && k8s_argv+=(--task-meta "$task_meta")
    [[ -n "$claude_credentials_resolved" ]] && k8s_argv+=(--claude-credentials "$claude_credentials_resolved")
    export FORK_SANDBOX_CLAUDE_CREDENTIALS_VIA="$claude_credentials_via"
    export FORK_SANDBOX_CLAUDE_CREDENTIALS_RESOLVED=1
    for k8s_grant_fwd in "${k8s_allow_ns_raw[@]}"; do k8s_argv+=(--allow-namespace "$k8s_grant_fwd"); done
    for k8s_grant_fwd in "${k8s_reach_probe_raw[@]}"; do k8s_argv+=(--reach-probe "$k8s_grant_fwd"); done
    for k8s_grant_fwd in "${k8s_host_alias_raw[@]}"; do k8s_argv+=(--host-alias "$k8s_grant_fwd"); done
    for k8s_grant_fwd in "${k8s_agent_resources_raw[@]}"; do k8s_argv+=(--agent-resources "$k8s_grant_fwd"); done
    for k8s_grant_fwd in "${k8s_extra_refs_raw[@]}"; do k8s_argv+=(--extra-ref "$k8s_grant_fwd"); done
    # Step 1's own seat: --harness/--model mean the legacy single-leg
    # shape in runner mode, same as the legacy --k8s dispatch's own
    # --harness/--model flags above, and cmd_submit reads them as plain
    # HARNESS/MODEL record keys, never as a seat to run.
    k8s_step1_harness="$composed_step1_harness"
    [[ "$k8s_step1_harness" == "pi-local" ]] && k8s_step1_harness="pi"
    k8s_argv+=(--harness "$k8s_step1_harness")
    [[ -n "$composed_step1_model" ]] && k8s_argv+=(--model "$composed_step1_model")
    # --session-state was already validated (and resolved to a realpath)
    # above, against the pipeline's own first code step's real harness,
    # not this phantom seat's; --resume-session and --session-id were
    # already regex-checked there too -- see the comment above this
    # block for why these three, unlike the rest of the composed
    # coherence block's "redundant with the preamble" flags, still have
    # to reach cmd_submit.
    [[ -n "$session_state" ]] && k8s_argv+=(--session-state "$session_state")
    [[ -n "$resume_session" ]] && k8s_argv+=(--resume-session "$resume_session")
    [[ -n "$session_id_arg" ]] && k8s_argv+=(--session-id "$session_id_arg")
    k8s_argv+=(--branch "$branch" "$project_path" "$handoff_file")
    exec "$script_dir/fork-sandbox-k8s.sh" "${k8s_argv[@]}"
fi

# run_scope_cmd is empty (no wrapping) when the scope isn't available -- see
# its own assignment near session_name above. Either way this is what tmux
# spawns as the pane's command, and what --foreground execs into directly.
runner_argv=("${run_scope_cmd[@]}" "$run_dir/run.sh")

where="here, in the foreground"
if ! $foreground; then
    # run_scope_pane_env (see its own assignment near session_name above) is
    # applied here, to the pane's own command line via `env`, rather than to
    # `tmux new-session` via `-e` -- `-e` needs tmux 3.2+, and this launch
    # must keep working on the older tmux still shipped by several current
    # distros.
    pane_argv=("${runner_argv[@]}")
    if (( ${#run_scope_pane_env[@]} > 0 )); then
        pane_argv=(env "${run_scope_pane_env[@]}" "${runner_argv[@]}")
    fi
    # -d leaves it detached, so this never takes the caller's focus and never
    # adds a window to the caller's session. It also works outside tmux: with
    # no server running, tmux starts one.
    if ! tmux new-session -d -s "$session_name" -n "$session_name" \
        -c "${origin_repo:-$run_dir}" "${pane_argv[@]}"; then
        echo "Error: tmux could not start a session. Run it here with" >&2
        echo "--foreground, or start the generated runner yourself:" >&2
        echo "$run_dir/run.sh" >&2
        exit 1
    fi
    if $require_services; then
        # The detached launcher must report a startup refusal as its own
        # non-zero exit, while a successful startup remains detached.
        while [[ ! -s "$run_dir/services-startup" ]]; do
            if ! tmux has-session -t "$session_name" 2>/dev/null; then
                # The runner may have completed between the file check and
                # this query. Its startup result wins over tmux liveness.
                if [[ ! -s "$run_dir/services-startup" ]]; then
                    echo "fork-sandbox: required services did not start; see $run_dir/sandbox.log." >&2
                    exit 1
                fi
                break
            fi
            sleep 0.1
        done
        if [[ "$(cat "$run_dir/services-startup")" != ok ]]; then
            cat "$run_dir/services-startup" >&2
            exit 1
        fi
    fi
    where="detached tmux session $session_name"
fi

# Its own leading newline, so an unused line adds nothing to the block.
checkout_line=""
if [[ -n "$checkout_ref" ]]; then
    # Review-only keeps the requested review base separate from the commit
    # the clone starts at; ordinary runs set both variables to the checkout.
    checkout_line="$(printf '\n  start:    %s (%.12s)' "$checkout_ref" "$checkout_sha")"
fi

if $no_repo; then
    branch_line="(none -- --no-repo run, nothing is fetched back)"
else
    branch_line="$branch  ->  $origin_repo$checkout_line"
fi
harness_line="$harness"
[[ -z "$model" ]] || harness_line="$harness  ($model)"

cat <<EOF
fork-sandbox: launched in $where
  harness:  $harness_line
  branch:   $branch_line
  clone:    $clone_dir
  run dir:  $run_dir
  log:      $run_dir/events.jsonl

EOF

# Only claude speaks the stream-json the formatter renders. Every other harness
# writes something else — pi plain text, codex its own JSONL — so point at what
# does hold the output instead of at commands that print nothing. Keyed on the
# formatter rather than on a harness name, so a harness added later cannot
# promise a rendered log it does not produce.
if [[ -z "$run_formatter" ]]; then
    cat <<EOF
  watch:    $status_cmd --monitor-terminal $run_dir   (silent until the run ends, then the summary)
  status:   $status_cmd $run_dir
  output:   $run_dir/events.jsonl   ($harness's own output, whatever the name says)
EOF
else
    cat <<EOF
  watch:    $status_cmd --monitor-terminal $run_dir
  follow:   $status_cmd --follow $run_dir   (every event, live, for a terminal)
  status:   $status_cmd $run_dir
  result:   $status_cmd --result $run_dir
EOF
fi

if ! $foreground; then
    cat <<EOF
  attach:   tmux attach -t $session_name
            (from inside tmux: tmux switch-client -t $session_name)

Nothing in the tmux session needs input, and the run directory holds
everything worth reading, so attach only to troubleshoot.
EOF
    if (( keep_open )); then
        echo "It stays open on a shell when the run ends. Close it yourself."
    else
        echo "It closes when the run ends, so a session that is still there"
        echo "means the work is still going."
    fi
fi

if $no_repo; then
    fetch_note="When it exits, nothing is fetched back: a --no-repo run has no branch."
else
    fetch_note="When it exits, branch
'$branch' is fetched into $origin_repo on its own."
fi
cat <<EOF

The session is headless and needs no keypress. $fetch_note
It sees committed state only, has no global ~/.claude, no ssh keys and no
tailnet, and it cannot push.
EOF

if [[ "$harness" == "pi" && "$network" != "sealed" ]]; then
    cat <<EOF
The OpenRouter key in $harness_env_file is the one
credential inside. No Claude token is copied, so this run cannot spend
the subscription. pi has the commit-then-review skill and the script
toolbox, but writes plain text, so read
$run_dir/events.jsonl rather than --result. Its session
is copied to $run_dir/pi-session when the run
ends, and the summary reports what the run cost from it.
EOF
elif [[ "$harness" == "pi" && "$network" == "sealed" ]]; then
    cat <<EOF
This sandbox has no network at all, and the model it runs on is one you
host, so the implement leg holds no credential and costs nothing. Nothing
can be installed or fetched in there — the clone, its provisioned
dependencies and any per-run services are all it has. pi has the
commit-then-review skill and the script toolbox, but writes plain text, so
read
$run_dir/events.jsonl rather than --result. Its session
is copied to $run_dir/pi-session when the run ends.
EOF
    if [[ "$review_harness_given" == true \
        && "${review_network:-}" != "sealed" ]]; then
        cat <<EOF
Its review leg does not share that seal: --review-harness $review_harness
runs in a separate, networked sandbox that carries whatever credential
$review_harness needs and can cost money. See review_sandbox_cmd in
$run_dir/run.sh for exactly what it sends where.
EOF
    fi
    # Survives the cap-scalar retirement, same reason as the earlier reads:
    # this paragraph names the fixed legacy maintainer seat
    # ($maintainer_harness, maintainer_sandbox_cmd in run.sh), which only
    # exists when a legacy maintainer tier is on. A bare run_step_kind scan
    # would also fire for a composed maintainer step, printing a paragraph
    # naming a harness and a run.sh variable that step never has.
    if (( maintainer_loop_cap > 0 )) \
        && [[ "${maintainer_network:-}" != "sealed" ]]; then
        cat <<EOF
Its maintainer legs do not share that seal either: --maintainer-harness
$maintainer_harness runs in a separate, networked sandbox that carries
whatever credential $maintainer_harness needs and can cost money. See
maintainer_sandbox_cmd in $run_dir/run.sh for exactly what it sends where.
EOF
    fi
elif [[ "$harness" == "codex" ]]; then
    cat <<EOF
The sandbox carries a live Codex access token so it can reach the model, but
its refresh token is replaced with a placeholder. It has no GitHub token or
other service credential and cannot rotate the host's Codex sign-in.
EOF
elif [[ "$harness" == "agy" ]]; then
    if [[ "$network" == "sealed" ]]; then
        agy_reach="It has no network: the bridge to that proxy is its only way out."
    else
        agy_reach="Pinned egress still reaches the internet, but no key leaves with it."
    fi
    cat <<EOF
The sandbox holds only a fixed placeholder Gemini key, which is worth
nothing. The real key stays on this host, in a per-run proxy that adds it
to each request the sandbox makes through its bridge and stops when the
run ends. $agy_reach
No Google login of any kind is inside.
EOF
else
    cat <<EOF
The sandbox carries a short-lived Claude access token so it can reach the
model; its refresh token is replaced with a placeholder, so it cannot mint
another. It has no other API key or service credential.
EOF
fi

cat <<EOF
Review the branch before you build it.
EOF

if $foreground; then
    exec "${runner_argv[@]}"
fi

if $wait_requested; then
    # Reuse fork-sandbox-status.sh's own terminal-state detection rather
    # than re-implement it: it already exits 0 on every terminal state
    # (done, failed, abandoned, gone, never-started), which is exactly why
    # the exit-code remapping below is needed -- the watcher's own exit
    # status never carries the run's outcome, only whether it got to look.
    watch_rc=0
    if [[ -n "$wait_timeout_arg" ]]; then
        "$FS_TIMEOUT" --foreground "$wait_timeout_arg" \
            "$script_dir/fork-sandbox-status.sh" --monitor-terminal "$run_dir" \
            || watch_rc=$?
    else
        "$script_dir/fork-sandbox-status.sh" --monitor-terminal "$run_dir" \
            || watch_rc=$?
    fi

    if [[ -n "$wait_timeout_arg" ]] && (( watch_rc == 124 )); then
        # watch_rc==124 means $FS_TIMEOUT killed the watcher before it
        # returned on its own -- fork-sandbox-status.sh only ever exits via
        # its own terminal-state branches, which is exactly what "returned
        # on its own" means here. That holds even if $run_dir/exit-code is
        # already on disk: the runner writes exit-code, then cleans up,
        # then fetches the branch, and only then writes summary.txt
        # (fork-sandbox-status.sh's done|failed branch blocks up to 120s
        # for that file precisely because of that gap). A kill landing in
        # that window means the branch may not have crossed back yet, so
        # exit-code's presence is not proof the run is over -- only
        # status.sh returning on its own is. Report the timeout
        # unconditionally rather than risk exiting 0 for a branch that
        # is not there yet.
        echo "fork-sandbox run --wait: timed out after ${wait_timeout_arg}s; the run" >&2
        echo "is STILL RUNNING, untouched. Stop it with 'fork-sandbox stop" >&2
        echo "$run_dir', or keep waiting with 'fork-sandbox-status.sh" >&2
        echo "--monitor-terminal $run_dir'." >&2
        exit 124
    fi

    if (( watch_rc != 0 )); then
        # status.sh --monitor-terminal exits 0 on EVERY terminal state, so
        # any other non-zero watcher exit -- a die out of status.sh,
        # $FS_TIMEOUT itself failing (125), an exec failure (126/127) --
        # means the watcher never certified a terminal state, and the
        # exit-code file below may describe a run that is still fetching
        # its branch back, or not exist yet for a run still going. Mapping
        # it would label the WATCHER's failure as the RUN's outcome; say
        # what actually happened instead.
        echo "fork-sandbox run --wait: the watcher exited $watch_rc without reaching" >&2
        echo "a terminal state, so the run's outcome is unknown -- it may still be" >&2
        echo "running, untouched. Check 'fork-sandbox-status.sh $run_dir', or keep" >&2
        echo "waiting with 'fork-sandbox-status.sh --monitor-terminal $run_dir'." >&2
        exit 125
    fi

    if [[ -f "$run_dir/exit-code" && ! -L "$run_dir/exit-code" ]]; then
        run_rc="$(tr -dc '0-9-' < "$run_dir/exit-code")"
        # 10#$run_rc forces base-10: without it, bash's (( )) reads a
        # leading-zero numeral (e.g. "018", "0377") as octal, which either
        # errors out a valid code (018 has no digit 8 in octal) or lets a
        # too-large value slip through the <=255 guard (0377 octal ==
        # 255) only for the exit builtin below to reinterpret it as
        # decimal 377, truncated mod 256 -- exactly the laundering this
        # check exists to prevent.
        if [[ "$run_rc" =~ ^[0-9]+$ ]] && (( 10#$run_rc <= 255 )); then
            exit "$run_rc"
        fi
        echo "fork-sandbox run --wait: $run_dir/exit-code does not hold a valid" >&2
        echo "exit code ('$run_rc'); treating the run as failed." >&2
        exit 1
    fi

    # No exit-code file after a terminal wait: the run dir is gone, the
    # runner was abandoned (pid dead, nothing written), or it never
    # started (no pid file at all). Name which, in one line, so a consumer
    # capturing only the tail of --wait's own output still sees it.
    if [[ ! -d "$run_dir" ]]; then
        echo "fork-sandbox run --wait: gone -- the run directory $run_dir was removed." >&2
    elif [[ -f "$run_dir/pid" && ! -L "$run_dir/pid" ]]; then
        wait_pid="$(tr -dc '0-9' < "$run_dir/pid")"
        if [[ -n "$wait_pid" ]] && kill -0 "$wait_pid" 2>/dev/null; then
            echo "fork-sandbox run --wait: no exit code after a terminal wait; the" >&2
            echo "runner ($wait_pid) is still alive. Treating this as abandoned." >&2
        else
            echo "fork-sandbox run --wait: abandoned -- the runner is gone and wrote" >&2
            echo "no exit code." >&2
        fi
    else
        echo "fork-sandbox run --wait: never started -- no pid file was ever" >&2
        echo "written." >&2
    fi
    exit 125
fi
