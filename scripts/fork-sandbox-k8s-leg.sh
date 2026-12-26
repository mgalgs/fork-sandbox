#!/usr/bin/env bash
# fork-sandbox-k8s-leg.sh -- one leg's harness invocation, inside the pod
#
# The pod's counterpart of claude-sandboxed/pi-sandboxed: the thing a
# *_sandbox_cmd array in a generated run.sh actually execs. There is no
# sandbox backend here -- the pod's own confinement (NetworkPolicy, no
# bwrap) already does what claude-sandboxed/pi-sandboxed's bwrap layer
# does locally -- so this script is a thin, unconfined translation from
# "harness, model, clone, extra args" into the right argv and env, then
# an `exec` into it: stdin/stdout/stderr pass through exactly as the
# caller (fork-sandbox-runner.sh's own leg-running machinery, which tees
# and classifies output the same way for every leg, local or pod) set
# them up, and the exit code is the harness's own, never this script's.
#
# Usage: fork-sandbox-k8s-leg.sh --harness claude|pi|codex --model MODEL \
#     --clone DIR -- [EXTRA_ARG...]
#
# The prompt arrives on this script's own stdin, unread here -- `exec`
# hands the harness the same file descriptor unchanged.
#
# EXTRA_ARG carries whatever the leg's own seat needs that is not
# harness/model: --settings PATH for a claude leg (rendered by the
# launcher's fs_leg_settings_for_prefix, the same inbox-hook/stop-guard
# settings file every local claude leg gets), --session-dir/--session-id
# for a pi leg's --session-state continuity, --resume for a claude
# implement leg resuming a prior session. These ride verbatim into the
# harness's own argv, in the position each harness expects them (see
# below); this script interprets only a claude leg's --resume, to rerun
# fresh when the resume finds no transcript.
#
# A codex leg's model provider (the per-run proxy) is passed as `-c`
# overrides AND written into the leg's ${CODEX_HOME:-$HOME/.codex}/config.toml
# before codex starts (codex_write_provider_config), because a codex
# process the leg itself starts -- an agent running `codex review` -- gets
# none of its parent's `-c` flags and would otherwise fall back to the
# default endpoint, which the pod cannot reach. The token is not written:
# the provider names an env var (env_key), whose value is a fixed
# non-secret placeholder that every child inherits. The write happens only
# in a pod (KUBERNETES_SERVICE_HOST set) on a codex home holding no
# auth.json -- the pod's own fresh home never holds one -- so an operator's
# real codex home is never touched, even if this script runs off-cluster.

set -euo pipefail

usage() {
    echo "Usage: fork-sandbox-k8s-leg.sh --harness claude|pi|codex --model MODEL --clone DIR -- [EXTRA_ARG...]" >&2
}

# codex_write_provider_config <codex-home> <base-url>: writes the
# fork_sandbox provider, exactly the settings the `-c` overrides below
# carry, into <codex-home>/config.toml, merging with any config.toml
# already there: its other content is kept, and its own model_provider
# and [model_providers.fork_sandbox] (table, subtables or dotted root
# keys) are replaced, so these settings win. Skipped, with a note, off a
# pod or on a codex home that holds an auth.json (a real login's home,
# never one fork-sandbox made for the pod). Never fatal: the `-c` flags
# still carry the provider for the leg itself.
codex_write_provider_config() {
    local home="$1" url="$2" cfg tmp esc marker
    marker='# fork-sandbox-k8s-leg: per-run codex provider'
    if [[ -z "${KUBERNETES_SERVICE_HOST:-}" ]]; then
        echo "fork-sandbox-k8s-leg: not in a pod; leaving $home/config.toml alone" >&2
        return 0
    fi
    if [[ -e "$home/auth.json" ]]; then
        echo "fork-sandbox-k8s-leg: $home holds a codex login, so it is not this pod's; leaving its config.toml alone" >&2
        return 0
    fi
    cfg="$home/config.toml"
    esc="${url//\\/\\\\}"
    esc="${esc//\"/\\\"}"
    (
        umask 077
        mkdir -p -- "$home" || exit 1
        tmp="$(mktemp "$home/.config.toml.XXXXXX")" || exit 1
        {
            printf '%s\n' "$marker"
            printf 'model_provider = "fork_sandbox"\n'
            if [[ -f "$cfg" ]]; then
                awk -v marker="$marker" '
                    BEGIN { root = 1; skip = 0 }
                    $0 == marker { next }
                    /^[[:space:]]*\[/ {
                        root = 0
                        h = $0; gsub(/[[:space:]"]/, "", h)
                        skip = (h ~ /^\[model_providers\.fork_sandbox(\.|\])/)
                        if (skip) next
                    }
                    skip { next }
                    root && /^[[:space:]]*model_provider[[:space:]]*=/ { next }
                    root && /^[[:space:]]*"?model_providers"?\."?fork_sandbox"?\./ { next }
                    { print }' "$cfg"
            fi
            printf '\n[model_providers.fork_sandbox]\n'
            printf 'name = "fork-sandbox"\n'
            printf 'base_url = "%s"\n' "$esc"
            printf 'env_key = "FORK_SANDBOX_CODEX_PLACEHOLDER"\n'
            printf 'wire_api = "responses"\n'
            printf 'requires_openai_auth = false\n'
            printf 'supports_websockets = false\n'
        } > "$tmp" && mv -f -- "$tmp" "$cfg" || { rm -f -- "$tmp"; exit 1; }
    ) || echo "fork-sandbox-k8s-leg: could not write $cfg; only the -c flags carry the provider" >&2
    return 0
}

harness="" model="" clone_dir=""
while (( $# )); do
    case "$1" in
        --harness) harness="${2:?--harness requires claude or pi}"; shift 2 ;;
        --model)
            if (( $# < 2 )); then
                echo "Error: --model requires a model id." >&2
                usage
                exit 1
            fi
            model="$2"; shift 2 ;;
        --clone) clone_dir="${2:?--clone requires a directory}"; shift 2 ;;
        --) shift; break ;;
        *) echo "Error: unknown option '$1'." >&2; usage; exit 1 ;;
    esac
done

[[ -n "$harness" ]] || { echo "Error: --harness is required." >&2; usage; exit 1; }
if [[ -z "$model" && "$harness" != codex ]]; then
    echo "Error: --model is required for $harness." >&2
    usage
    exit 1
fi
[[ -n "$clone_dir" ]] || { echo "Error: --clone is required." >&2; usage; exit 1; }
cd -- "$clone_dir"

case "$harness" in
    claude)
        : "${CLAUDE_PROXY_BASE_URL:?CLAUDE_PROXY_BASE_URL must be set for a claude leg}"
        # Same alias rule as the single-leg entrypoint's own claude
        # invocation (run_claude_attempt): the CLI grants a model its
        # native 1M window only when ANTHROPIC_BASE_URL is unset or
        # api.anthropic.com -- behind this leg's proxy it falls back to
        # 200k unless the id carries the CLI's own [1m] alias.
        claude_model="$model"
        case "$claude_model" in
            opus|sonnet|fable) claude_model+="[1m]" ;;
        esac
        # One line naming the model the CLI actually gets, so the window
        # this leg runs with can be confirmed from its log alone.
        echo "fork-sandbox-k8s-leg: claude model: $claude_model (--model $model)" >&2
        # A fresh per-leg state directory, the same mechanism
        # claude_hook_leg gives each continuation locally -- a composed
        # pipeline's legs share this pod's one /tmp, so without a fresh
        # directory per leg, the commit guard's refusal count and the
        # inbox hook's nudge/seen markers would carry over from one
        # leg's conversation into the next's, which never happens
        # locally (each leg there is its own fresh invocation too).
        hook_dir="$(mktemp -d -- "${TMPDIR:-/tmp}/fs-leg-hook.XXXXXX")"
        guard_state="$hook_dir/stop-guard-refusals"
        claude_argv=(claude --dangerously-skip-permissions --print --verbose
            --output-format stream-json --model "$claude_model"
            --include-hook-events)
        orig_args=("$@") fresh_args=() resuming=0
        while (( $# )); do
            if [[ "$1" == --resume && $# -ge 2 ]]; then
                resuming=1; shift 2; continue
            fi
            fresh_args+=("$1"); shift
        done
        claude_env=(env
            ANTHROPIC_BASE_URL="$CLAUDE_PROXY_BASE_URL" \
            CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 \
            DISABLE_AUTOUPDATER=1 \
            BASH_MAX_TIMEOUT_MS=3600000 \
            TERM=dumb \
            FORK_SANDBOX_STOP_GUARD_STATE="$guard_state" \
            FORK_SANDBOX_NUDGE_MARKER="$hook_dir/nudged" \
            FORK_SANDBOX_NUDGE_REMINDED="$hook_dir/nudge-reminded" \
            FORK_SANDBOX_STALE_REMINDED="$hook_dir/stale-reminded" \
            FORK_SANDBOX_INBOX_SEEN="$hook_dir/inbox-seen" \
            FORK_SANDBOX_NUDGE_BASELINE="$hook_dir/nudge-baseline")
        if (( ! resuming )); then
            exec "${claude_env[@]}" "${claude_argv[@]}" "${fresh_args[@]}"
        fi
        # A resume that finds no usable transcript reruns fresh, as the
        # single-leg entrypoint does. The pattern must match claude-sandboxed
        # RESUME_FAIL_RE literally; a false positive reruns finished work.
        resume_fail_re='no conversation found with session id:'
        resume_fail_re+='|corrupt.*(session|transcript|conversation)'
        resume_fail_re+='|failed to (load|parse|read).*(session|transcript|conversation)'
        prompt_file="$hook_dir/prompt" resume_err="$hook_dir/resume-stderr"
        cat > "$prompt_file"
        rc=0
        "${claude_env[@]}" "${claude_argv[@]}" "${orig_args[@]}" \
            < "$prompt_file" 2> "$resume_err" || rc=$?
        cat -- "$resume_err" >&2
        if (( rc == 0 )) || ! grep -qiE "$resume_fail_re" "$resume_err"; then
            exit "$rc"
        fi
        printf '\nfork-sandbox-k8s-leg: resume failed, retrying fresh\n' >&2
        exec "${claude_env[@]}" "${claude_argv[@]}" "${fresh_args[@]}" \
            < "$prompt_file"
        ;;
    pi)
        # The listing-spelling rewrite: a pi model id a run was launched
        # with may differ, case-only, from the proxy's own catalog
        # spelling (see discover_pipeline_pi_facts), and ~/.pi/agent's
        # models.json is written under the LISTING's spelling -- so a
        # mismatched MODEL here would name an id pi's own config does
        # not carry. The map is JSON {"configured-id": "listing-id",
        # ...}; absent file or absent key both mean "no rewrite needed".
        pi_model="$model"
        pi_model_map="${FORK_SANDBOX_K8S_PI_MODEL_MAP:-/work/pi-model-map.json}"
        if [[ -f "$pi_model_map" ]]; then
            mapped="$(jq -r --arg id "$model" '.[$id] // empty' "$pi_model_map" 2>/dev/null || true)"
            [[ -n "$mapped" ]] && pi_model="$mapped"
        fi
        # Same order run_pi_coding_leg already uses, pod-side: --mode
        # json -p right after --model, extra args (--session-dir et al.)
        # after that. This is the entrypoint's own single-leg order, not
        # fork-sandbox.sh's local harness_cmd order (--mode json -p
        # last) -- a CLI's own flag order has no behavioral meaning, and
        # matching the pod's own proven invocation here is narrower than
        # reconciling it with the host's.
        exec pi --provider proxy --model "$pi_model" --mode json -p "$@"
        ;;
    codex)
        : "${CODEX_PROXY_BASE_URL:?CODEX_PROXY_BASE_URL must be set for a codex leg}"
        codex_write_provider_config "${CODEX_HOME:-$HOME/.codex}" "$CODEX_PROXY_BASE_URL"
        # A custom Responses provider takes a fixed placeholder bearer.
        # The per-run proxy replaces it with the host's access token.
        # This home is wiped between legs by leg-loop.sh; no real Codex
        # auth.json is installed here or mounted into this container.
        codex_model_args=()
        [[ -n "$model" ]] && codex_model_args=(--model "$model")
        exec env FORK_SANDBOX_CODEX_PLACEHOLDER=sandbox \
            codex exec --json --dangerously-bypass-approvals-and-sandbox \
            --ignore-rules "${codex_model_args[@]}" \
            -c 'model_provider="fork_sandbox"' \
            -c 'model_providers.fork_sandbox.name="fork-sandbox"' \
            -c "model_providers.fork_sandbox.base_url=\"$CODEX_PROXY_BASE_URL\"" \
            -c 'model_providers.fork_sandbox.env_key="FORK_SANDBOX_CODEX_PLACEHOLDER"' \
            -c 'model_providers.fork_sandbox.wire_api="responses"' \
            -c 'model_providers.fork_sandbox.requires_openai_auth=false' \
            -c 'model_providers.fork_sandbox.supports_websockets=false' \
            "$@" -
        ;;
    *)
        echo "Error: --harness must be 'claude', 'pi' or 'codex', got '$harness'." >&2
        exit 1
        ;;
esac
