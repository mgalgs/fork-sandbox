#!/usr/bin/env bash
# fork-sandbox-dispatcher-test.sh — Exercise the git-style fork-sandbox router
#
# Usage: tests/fork-sandbox-dispatcher-test.sh
#
# It covers:
#   - every verb routes to its implementing script with its arguments
#     passed through unchanged, including option order, spaces, and empty
#     arguments.
#   - a leading -h/--help prints the usage (which names every verb) and a
#     -h/--help after a verb reaches the verb's own script.
#   - no arguments, and an unknown verb, both exit 2 with the usage or the
#     full verb list on stderr -- the list names every verb.
#   - a target's exit code propagates, and a missing target fails with a
#     message naming the script.

set -uo pipefail

repo_dir="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
dispatcher="$repo_dir/scripts/fork-sandbox"

pass=0
fail=0
tmpdirs=()

cleanup() {
    local d
    for d in "${tmpdirs[@]-}"; do
        [[ -n "$d" && -d "$d" ]] && rm -rf -- "$d"
    done
}
trap cleanup EXIT

ok() { printf '  ok    %s\n' "$1"; pass=$(( pass + 1 )); }
no() { printf '  FAIL  %s\n' "$1"; [[ -n "${2:-}" ]] && printf '        %s\n' "$2"; fail=$(( fail + 1 )); }

check() {
    local label="$1" expected="$2" actual="$3"
    if [[ "$expected" == "$actual" ]]; then
        ok "$label"
    else
        no "$label" "expected '$expected', got '$actual'"
    fi
}

tmp="$(mktemp -d)"
tmpdirs+=("$tmp")
cp "$dispatcher" "$tmp/fork-sandbox"
chmod +x "$tmp/fork-sandbox"

for target in fork-sandbox.sh fork-sandbox-status.sh fork-sandbox-say.sh \
    fork-sandbox-stop.sh fork-sandbox-prune.sh fork-sandbox-k8s.sh sandbox-run-log.py \
    fork-sandbox-k8s-services-parse.py \
    fork-sandbox-mail.sh fork-sandbox-mail-api.py fork-sandbox-mail-forward.py \
    fork-sandbox-fleet.sh \
    fork-sandbox-postmaster.sh; do
    cat > "$tmp/$target" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "${0##*/}"
for arg in "$@"; do printf '%s\n' "$arg"; done
STUB
    chmod +x "$tmp/$target"
done

run_case() {
    local label="$1" expected="$2"
    shift 2
    local actual status
    actual="$("$tmp/fork-sandbox" "$@" 2>"$tmp/err")"
    status=$?
    if ((status == 0)); then
        check "$label" "$expected" "$actual"
    else
        no "$label" "expected exit 0, got $status"
    fi
}

printf '== fork-sandbox dispatcher ==\n'
run_case 'run passes arguments' $'fork-sandbox.sh\nproj\nhandoff' run proj handoff
run_case 'run preserves option order' \
    $'fork-sandbox.sh\n--harness\ncodex\n--model\nluna\nproj\nhandoff' \
    run --harness codex --model luna proj handoff
run_case 'run preserves codex extra arguments' \
    $'fork-sandbox.sh\n--harness\ncodex\n--codex-args\n-c model_reasoning_effort="high"\nproj\nhandoff' \
    run --harness codex --codex-args '-c model_reasoning_effort="high"' proj handoff
run_case 'status passes arguments' $'fork-sandbox-status.sh\n--monitor\n/run/dir' \
    status --monitor /run/dir
run_case 'say preserves spaces' $'fork-sandbox-say.sh\n/run/dir\ntwo words' \
    say /run/dir 'two words'
"$tmp/fork-sandbox" say /run/dir '' > "$tmp/empty-actual" 2> "$tmp/err"
printf '%s\n%s\n%s\n' fork-sandbox-say.sh /run/dir '' > "$tmp/empty-expected"
if cmp -s "$tmp/empty-expected" "$tmp/empty-actual"; then
    ok 'empty argument survives'
else
    no 'empty argument survives'
fi
run_case 'stop passes arguments' $'fork-sandbox-stop.sh\n--timeout\n30\n/run/dir' \
    stop --timeout 30 /run/dir
run_case 'prune passes arguments' $'fork-sandbox-prune.sh\n--dry-run\n--older-than\n30' \
    prune --dry-run --older-than 30
run_case 'k8s sub-verb passes through' \
    $'fork-sandbox-k8s.sh\nsubmit\n--branch\nx\nproj\nhandoff' \
    k8s submit --branch x proj handoff
run_case 'k8s --cluster passes through ahead of the verb' \
    $'fork-sandbox-k8s.sh\n--cluster\nhome\nadopt\n--run-dir\n/run/dir' \
    k8s --cluster home adopt --run-dir /run/dir
run_case 'log passes arguments' $'sandbox-run-log.py\nlist\n--days\n14' \
    log list --days 14
run_case 'validate-services passes the file through' \
    $'fork-sandbox-k8s-services-parse.py\n.agents/sandbox-services/services.yaml' \
    validate-services .agents/sandbox-services/services.yaml
run_case 'configure prepends configure' $'fork-sandbox.sh\nconfigure\n--dry-run' \
    configure --dry-run
run_case 'adopt rewrites to k8s adopt --run-dir' \
    $'fork-sandbox-k8s.sh\nadopt\n--run-dir\n/run/dir' \
    adopt /run/dir
# --help/-h right after the verb must reach cmd_adopt's own help text, not
# get swallowed as --run-dir's value: a blind rewrite would otherwise turn
# `fork-sandbox adopt --help` into a lookup for a run directory literally
# named "--help". The no-argument case (`adopt` alone, which still rewrites
# to `adopt --run-dir` with nothing after it) is cmd_adopt's own problem to
# report cleanly, not the dispatcher's -- covered in fork-sandbox-k8s-test.sh.
run_case 'adopt --help passes through as --help, not a run-dir value' \
    $'fork-sandbox-k8s.sh\nadopt\n--help' \
    adopt --help
run_case 'adopt -h passes through as --help too' \
    $'fork-sandbox-k8s.sh\nadopt\n--help' \
    adopt -h
run_case 'mail passes arguments' $'fork-sandbox-mail.sh\nlist' mail list
run_case 'mail-api passes arguments' \
    $'fork-sandbox-mail-api.py\nserve\n--tokens\nt' mail-api serve --tokens t
run_case 'mail-forward passes arguments' \
    $'fork-sandbox-mail-forward.py\n--setup\n--context\nc' mail-forward --setup --context c
run_case 'fleet passes arguments' $'fork-sandbox-fleet.sh\ncheck' fleet check
run_case 'postmaster passes arguments' $'fork-sandbox-postmaster.sh\nstatus' postmaster status
run_case 'help after verb reaches target' $'fork-sandbox.sh\n--help' run --help

help="$("$tmp"/fork-sandbox --help)"
if [[ "$help" == *'run'* && "$help" == *'status'* && "$help" == *'say'* &&
    "$help" == *'stop'* && "$help" == *'adopt'* &&
    "$help" == *'fork-sandbox prune [--dry-run]'* &&
    "$help" == *'configure'* && "$help" == *'k8s'* && "$help" == *'log'* &&
    "$help" == *'validate-services'* && "$help" == *'mail'* && "$help" == *'fleet'* &&
    "$help" == *'postmaster'* &&
    "$help" == *'fork-sandbox mail-api <serve|mint|check>'* &&
    "$help" == *'mail-api   fork-sandbox-mail-api.py'* &&
    "$help" == *'fork-sandbox mail-forward <--setup'* &&
    "$help" == *'mail-forward  fork-sandbox-mail-forward.py'* ]]; then
    ok '--help names all verbs'
else
    no '--help names all verbs' "$help"
fi
check '-h matches --help' "$help" "$("$tmp"/fork-sandbox -h)"

if "$tmp/fork-sandbox" > "$tmp/no-args-out" 2> "$tmp/no-args-err"; then
    no 'no arguments exits 2'
else
    check 'no arguments exits 2' 2 "$?"
fi
check 'no arguments uses stderr' '' "$(cat "$tmp/no-args-out")"
if [[ -s "$tmp/no-args-err" ]]; then
    ok 'no arguments prints usage on stderr'
else
    no 'no arguments prints usage on stderr'
fi

if "$tmp/fork-sandbox" frobnicate > /dev/null 2> "$tmp/unknown-err"; then
    no 'unknown verb exits 2'
else
    check 'unknown verb exits 2' 2 "$?"
fi
if grep -Fq "unknown verb 'frobnicate'" "$tmp/unknown-err"; then
    ok 'unknown verb names offender'
else
    no 'unknown verb names offender' "$(cat "$tmp/unknown-err")"
fi
if grep -qF 'Verbs: run status say stop prune adopt configure k8s log validate-services mail mail-api mail-forward fleet postmaster' \
        "$tmp/unknown-err"; then
    ok 'unknown verb lists every verb'
else
    no 'unknown verb lists every verb' "$(cat "$tmp/unknown-err")"
fi

printf '#!/usr/bin/env bash\nexit 3\n' > "$tmp/fork-sandbox.sh"
chmod +x "$tmp/fork-sandbox.sh"
if "$tmp/fork-sandbox" run > /dev/null 2> "$tmp/err"; then
    no 'target exit code propagates'
else
    check 'target exit code propagates' 3 "$?"
fi

rm "$tmp/fork-sandbox-status.sh"
if "$tmp/fork-sandbox" status > /dev/null 2> "$tmp/missing-err"; then
    no 'missing target exits 127'
else
    check 'missing target exits 127' 127 "$?"
fi
if grep -Fq 'cannot execute fork-sandbox-status.sh' "$tmp/missing-err"; then
    ok 'missing target names script'
else
    no 'missing target names script' "$(cat "$tmp/missing-err")"
fi

printf '\n%d passed, %d failed\n' "$pass" "$fail"
((fail == 0))
