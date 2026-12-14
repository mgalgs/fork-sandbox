#!/usr/bin/env bash
# fork-sandbox-mail-api-test.sh -- Exercise fork-sandbox-mail-api.py: the tokens
# file loader, mint, the auth rules, the verb allowlist and the size caps.
#
# Usage: tests/fork-sandbox-mail-api-test.sh
#
# Starts the server on 127.0.0.1 with an ephemeral port, a temp
# FORK_SANDBOX_MAIL_ROOT (the postmaster's state lives under it) and a tokens
# file made with `mint`. It is driven through the real client shim
# (`fork-sandbox mail --remote ...`) wherever the shim can express the case,
# and through a small raw HTTP helper for the malformed-request cases. No
# cluster, no network beyond loopback. The server is killed on exit.

set -uo pipefail

repo_dir="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
mail="$repo_dir/scripts/fork-sandbox-mail.sh"
pm="$repo_dir/scripts/fork-sandbox-postmaster.sh"
disp="$repo_dir/scripts/fork-sandbox"
api="$repo_dir/scripts/fork-sandbox-mail-api.py"

pass=0
fail=0
tmpdirs=()
server_pid=""
extra_pids=()

cleanup() {
    local d p
    for p in "${extra_pids[@]-}"; do
        [[ -n "$p" ]] && kill "$p" 2>/dev/null
    done
    if [[ -n "$server_pid" ]]; then
        kill "$server_pid" 2>/dev/null
        wait "$server_pid" 2>/dev/null
    fi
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

contains() {
    local label="$1" haystack="$2" needle="$3"
    case "$haystack" in
        *"$needle"*) ok "$label" ;;
        *) no "$label" "'$needle' not found in: $haystack" ;;
    esac
}

lacks() {
    local label="$1" haystack="$2" needle="$3"
    case "$haystack" in
        *"$needle"*) no "$label" "'$needle' found in: $haystack" ;;
        *) ok "$label" ;;
    esac
}

new_root() {
    local -n out_ref="$1"
    out_ref="$(mktemp -d)"
    tmpdirs+=("$out_ref")
}

work=""; new_root work
cd "$work" || exit 1
tok="$work/tokens"; mkdir -p "$tok"

# A raw HTTP client: one request, the status on stdout, the response body in
# $RESP. Options: --tool T, --stdin S, --stdin-file PATH, --file NAME=PATH (repeatable), --raw
# JSON (send this body as is), --claim-length N (send the headers only),
# --no-length, --method M, --path P, --header NAME=VALUE (repeatable), then
# `--` and the argv.
cat > "$work/xr.py" <<'PY'
import base64, http.client, json, os, sys

a = sys.argv[1:]
token_file = a.pop(0)
method, path, tool, stdin, raw = "POST", "/v1/exec", None, None, None
files, claim, no_length, argv, extra = {}, None, False, [], []
while a:
    o = a.pop(0)
    if o == "--tool": tool = a.pop(0)
    elif o == "--stdin": stdin = a.pop(0)
    elif o == "--stdin-file": stdin = open(a.pop(0)).read()
    elif o == "--file":
        n, _, p = a.pop(0).partition("=")
        files[n] = open(p, "rb").read()
    elif o == "--raw": raw = a.pop(0).encode()
    elif o == "--claim-length": claim = a.pop(0)
    elif o == "--no-length": no_length = True
    elif o == "--method": method = a.pop(0)
    elif o == "--path": path = a.pop(0)
    elif o == "--header": extra.append(a.pop(0).partition("="))
    elif o == "--": argv = a; break
if raw is None:
    req = {"tool": tool, "argv": argv}
    if stdin is not None:
        req["stdin_b64"] = base64.b64encode(stdin.encode()).decode()
    if files:
        req["files"] = {k: base64.b64encode(v).decode() for k, v in files.items()}
    raw = json.dumps(req).encode()
host, port = os.environ["API_HOSTPORT"].split(":")
conn = http.client.HTTPConnection(host, int(port), timeout=60)
conn.putrequest(method, path)
if token_file != "-":
    conn.putheader("Authorization", "Bearer " + open(token_file).read().strip())
for n, _, v in extra:
    conn.putheader(n, v)
if not no_length:
    conn.putheader("Content-Length", claim if claim is not None else str(len(raw)))
conn.endheaders()
if claim is None:
    conn.send(raw)
r = conn.getresponse()
open(os.environ["RESP"], "wb").write(r.read())
print(r.status)
PY
RESP="$work/resp"; export RESP

# Read one field of the last JSON response: rc, error, or the decoded
# stdout / stderr.
rjson() {
    python3 - "$RESP" "$1" <<'PY'
import base64, json, sys
d = json.load(open(sys.argv[1]))
k = sys.argv[2]
if k in ("stdout", "stderr"):
    sys.stdout.buffer.write(base64.b64decode(d[k + "_b64"]))
else:
    print(d.get(k, ""))
PY
}

xr() { python3 "$work/xr.py" "$@"; }

# Mint a token into $tok/<label>, and append its table line to $tokens_file.
mint_into() {
    local label="$1"; shift
    local out
    out="$("$api" mint --label "$label" "$@")" || return 1
    printf '%s\n' "$out" | sed -n 1p > "$tok/$label"
    printf '%s\n' "$out" | sed -n 2p >> "$tokens_file"
}

printf '== loader and mint ==\n'

good_hash="$(printf 'not a real token' | sha256sum | cut -d' ' -f1)"
other_hash="$(printf 'another one' | sha256sum | cut -d' ' -f1)"

refuses_tokens() {
    local label="$1" want="$2" content="$3" f="$work/refused.tokens" out rc
    printf '%s' "$content" > "$f"
    out="$(timeout 10 "$api" serve --tokens "$f" --listen 127.0.0.1:0 2>&1)"; rc=$?
    check "loader refuses $label: exit 2" "2" "$rc"
    contains "loader refuses $label: names it" "$out" "$want"
    lacks "loader refuses $label: no hash in the error" "$out" "$good_hash"
    lacks "loader refuses $label: no other hash in the error" "$out" "$other_hash"
    check "loader refuses $label: one line" "1" "$(printf '%s\n' "$out" | wc -l)"
}

refuses_tokens "a client with @operator" "opc" \
    "client $good_hash opc @operator read"$'\n'
refuses_tokens "a client with @operator among others" "opc2" \
    "client $good_hash opc2 @a,@operator -"$'\n'
refuses_tokens "a duplicate label" "dup" \
    "client $good_hash dup @a read"$'\n'"client $other_hash dup @b read"$'\n'
refuses_tokens "a shared hash" "two" \
    "client $good_hash one @a read"$'\n'"client $good_hash two @b read"$'\n'
refuses_tokens "an operator with caps" "opcaps" \
    "operator $good_hash opcaps - read"$'\n'
refuses_tokens "an operator with identities" "opid" \
    "operator $good_hash opid @a -"$'\n'
refuses_tokens "an unknown cap" "badcap" \
    "client $good_hash badcap @a read,write"$'\n'
refuses_tokens "an unknown role" "badrole" \
    "admin $good_hash badrole - -"$'\n'
refuses_tokens "a malformed identity" "badid" \
    "client $good_hash badid @A read"$'\n'
refuses_tokens "an identity with a trailing empty element" "trail" \
    "client $good_hash trail @a, read"$'\n'
refuses_tokens "a short line" "line 1" \
    "client $good_hash short @a"$'\n'
refuses_tokens "a short hash" "shorthash" \
    "client abcd shorthash @a read"$'\n'
refuses_tokens "an empty file" "no entries" ""
refuses_tokens "a comments-only file" "no entries" \
    "# nothing here"$'\n\n'

# The operator list: $FORK_SANDBOX_OPERATORS, same parse as the postmaster.
alice_line="client $good_hash alicec @alice read"$'\n'
printf '%s' "$alice_line" > "$work/alice.tokens"
out="$(env -u FORK_SANDBOX_OPERATORS timeout 10 "$api" check --tokens "$work/alice.tokens" 2>&1)"; rc=$?
check "loader accepts a client listing @alice when the env is unset: exit 0" "0" "$rc"
out="$(FORK_SANDBOX_OPERATORS=@alice,@operator timeout 10 "$api" check --tokens "$work/alice.tokens" 2>&1)"; rc=$?
check "loader refuses a client listing @alice under the operator list: exit 2" "2" "$rc"
contains "... naming the label" "$out" "alicec"
contains "... and the name" "$out" "@alice"
lacks "... and no hash" "$out" "$good_hash"
out="$(FORK_SANDBOX_OPERATORS=@alice,@operator timeout 10 "$api" serve --tokens "$work/alice.tokens" --listen 127.0.0.1:0 2>&1)"; rc=$?
check "serve refuses it too: exit 2" "2" "$rc"
for bad_ops in '@a,,@b' 'Bad' '@a,' '@a, @b'; do
    out="$(FORK_SANDBOX_OPERATORS="$bad_ops" timeout 10 "$api" check --tokens "$work/alice.tokens" 2>&1)"; rc=$?
    check "loader refuses FORK_SANDBOX_OPERATORS='$bad_ops': exit 2" "2" "$rc"
    check "... one line" "1" "$(printf '%s\n' "$out" | wc -l)"
    contains "... naming the variable" "$out" "FORK_SANDBOX_OPERATORS"
done
out="$(FORK_SANDBOX_OPERATORS=@alice,@operator "$api" mint --role client --label x --as @alice 2>&1)"; rc=$?
check "mint refuses --as @alice under that env: exit 2" "2" "$rc"
contains "... says why" "$out" "@alice"
out="$(FORK_SANDBOX_OPERATORS=@alice "$api" mint --role client --label x --as @operator 2>&1)"; rc=$?
check "the env list replaces the default: @operator is then a plain name" "0" "$rc"
out="$(FORK_SANDBOX_OPERATORS='@a,,@b' "$api" mint --role client --label x 2>&1)"; rc=$?
check "mint refuses a malformed env: exit 2" "2" "$rc"

# check: the count line, the one-line refusal, never a hash.
printf 'operator %s laptopchk - -\nclient %s c1 @c1 read\nclient %s c2 - -\n' \
    "$good_hash" "$other_hash" "$(printf 'third' | sha256sum | cut -d' ' -f1)" > "$work/good.tokens"
out="$("$api" check --tokens "$work/good.tokens" 2>&1)"; rc=$?
check "check: a good file exits 0" "0" "$rc"
check "check: prints the count line" "ok: 3 entries (1 operator, 2 client)" "$out"
out="$("$api" check --tokens "$work/alice.tokens" --bogus 2>&1)"; rc=$?
check "check: an unknown flag is refused" "2" "$rc"
printf 'client %s badcheck @a read,write\n' "$good_hash" > "$work/bad.tokens"
out="$("$api" check --tokens "$work/bad.tokens" 2>&1)"; rc=$?
check "check: a bad file exits 2" "2" "$rc"
contains "check: names the label" "$out" "badcheck"
check "check: never prints a 64-hex string" "0" \
    "$(printf '%s\n' "$out" | grep -cE '[0-9a-fA-F]{64}')"
check "check: a good file never prints one either" "0" \
    "$("$api" check --tokens "$work/good.tokens" 2>&1 | grep -cE '[0-9a-fA-F]{64}')"
out="$("$api" check --tokens "$work/does-not-exist" 2>&1)"; rc=$?
check "check: a missing file exits 2" "2" "$rc"
contains "check: --help lists the verb" "$("$api" --help)" "check --tokens"

out="$(timeout 10 "$api" serve --tokens "$work/does-not-exist" --listen 127.0.0.1:0 2>&1)"; rc=$?
check "loader refuses a missing file: exit 2" "2" "$rc"

tokens_file="$work/tokens.table"
: > "$tokens_file"

out="$("$api" mint --role client --label bad --as @operator --caps read 2>&1)"; rc=$?
check "mint refuses a client with @operator: exit 2" "2" "$rc"
contains "mint refuses a client with @operator: says why" "$out" "@operator"
out="$("$api" mint --role operator --label bad --caps read 2>&1)"; rc=$?
check "mint refuses an operator with caps: exit 2" "2" "$rc"
out="$("$api" mint --role client --label bad --caps write 2>&1)"; rc=$?
check "mint refuses an unknown cap: exit 2" "2" "$rc"
out="$("$api" mint --role client --label 'has space' 2>&1)"; rc=$?
check "mint refuses a malformed label: exit 2" "2" "$rc"
out="$("$api" mint --role boss --label x 2>&1)"; rc=$?
check "mint refuses an unknown role: exit 2" "2" "$rc"

minted="$("$api" mint --role client --label shape --as @a,@b --caps read,seen)"
check "mint prints two lines" "2" "$(printf '%s\n' "$minted" | wc -l)"
minted_token="$(printf '%s\n' "$minted" | sed -n 1p)"
minted_line="$(printf '%s\n' "$minted" | sed -n 2p)"
check "mint: the first line is a bare token" "1" \
    "$([[ "$minted_token" =~ ^[A-Za-z0-9_-]{43}$ ]] && echo 1 || echo 0)"
check "mint: the table line has the token's sha256" \
    "client $(printf '%s' "$minted_token" | sha256sum | cut -d' ' -f1) shape @a,@b read,seen" \
    "$minted_line"
lacks "mint: the table line does not hold the token" "$minted_line" "$minted_token"
check "mint writes no file" "0" "$(find . -maxdepth 1 -name 'shape*' | wc -l)"
minted="$("$api" mint --role client --label bare)"
contains "mint: no identities and no caps are '-'" "$(printf '%s\n' "$minted" | sed -n 2p)" " bare - -"

printf '== server ==\n'

new_root FORK_SANDBOX_MAIL_ROOT; export FORK_SANDBOX_MAIL_ROOT
new_root FORK_SANDBOX_CONFIG_DIR; export FORK_SANDBOX_CONFIG_DIR

mint_into laptop --role operator
mint_into ci-kickoff --role client --as @ci-kickoff --caps read,grant
mint_into bot --role client --as @bot
mint_into reader --role client --as @reader --caps read,seen
mint_into targeter --role client --as @targeter --caps target,read
mint_into upstreamer --role client --as @upstreamer --caps upstream,read
printf '# a comment\n\n' | cat - "$tokens_file" > "$tokens_file.new" && mv "$tokens_file.new" "$tokens_file"

server_log="$work/server.log"
"$api" serve --tokens "$tokens_file" --listen 127.0.0.1:0 2> "$server_log" &
server_pid=$!
for _ in $(seq 100); do
    grep -q '^listening on ' "$server_log" && break
    sleep 0.1
done
listen="$(sed -n 's/^listening on //p' "$server_log" | head -n 1)"
if [[ -z "$listen" ]]; then
    no "the server started on 127.0.0.1" "$(cat "$server_log")"
    printf '\n%s passed, %s failed\n' "$pass" "$fail"
    exit 1
fi
ok "the server started on $listen"
export API_HOSTPORT="$listen"

printf 'nope\n' > "$tok/wrong"

printf '== 1. healthz and auth ==\n'

check "healthz: 200" "200" "$(xr - --method GET --path /healthz)"
check "healthz: body is ok" "ok" "$(cat "$RESP")"
check "no token: 401" "401" "$(xr - --tool mail -- list)"
check "no token: a JSON error" "missing or bad token" "$(rjson error)"
check "a wrong token: 401" "401" "$(xr "$tok/wrong" --tool mail -- list)"
check "an empty token: 401" "401" "$(printf '\n' > "$tok/empty"; xr "$tok/empty" --tool mail -- list)"
check "a valid token: 200" "200" "$(xr "$tok/laptop" --tool mail -- list)"
check "an unknown path: 404" "404" "$(xr "$tok/laptop" --method GET --path /v1/nope)"
check "GET /v1/exec: 405" "405" "$(xr "$tok/laptop" --method GET --path /v1/exec)"
check "POST /healthz: 405" "405" "$(xr - --path /healthz)"
check "DELETE /v1/exec: 405" "405" "$(xr "$tok/laptop" --method DELETE --path /v1/exec)"

printf '== 3. who may post as whom ==\n'

seed="$("$mail" send --from @seed --to @bob --subject "seed thread" --body - <<< "seed" 2>/dev/null)"
check "a seed thread exists" "1" "$([[ -n "$seed" ]] && echo 1 || echo 0)"

check "a client sends as @operator: 403" "403" \
    "$(xr "$tok/ci-kickoff" --tool mail --stdin hi -- send --from @operator --to @x --subject s --body -)"
check "a client sends as @someone-else: 403" "403" \
    "$(xr "$tok/ci-kickoff" --tool mail --stdin hi -- send --from @someone-else --to @x --subject s --body -)"
check "a client replies as @operator: 403" "403" \
    "$(xr "$tok/ci-kickoff" --tool mail --stdin hi -- reply --from @operator --reply-to "$seed" --body -)"
check "no thread was made by the refusals" "1" "$(find "$FORK_SANDBOX_MAIL_ROOT/threads" -mindepth 1 -maxdepth 1 | wc -l)"
check "the operator sends as @operator: 200" "200" \
    "$(xr "$tok/laptop" --tool mail --stdin hi -- send --from @operator --to @x --subject s --body -)"
check "the operator's send ran: rc 0" "0" "$(rjson rc)"
check "the operator replies as @operator: rc 0" "0" \
    "$(xr "$tok/laptop" --tool mail --stdin hi -- reply --from @operator --reply-to "$seed" --body - >/dev/null; rjson rc)"
check "a client sends as itself: 200 rc 0" "0" \
    "$(xr "$tok/ci-kickoff" --tool mail --stdin hi -- send --from @ci-kickoff --to @x --subject s --body - >/dev/null; rjson rc)"
check "a client with no --from: passes through and MAIL refuses (rc 1)" "1" \
    "$(xr "$tok/ci-kickoff" --tool mail --stdin hi -- send --to @x --subject s --body - >/dev/null; rjson rc)"
check "--from given twice: 400" "400" \
    "$(xr "$tok/ci-kickoff" --tool mail --stdin hi -- send --from @ci-kickoff --from @operator --to @x --subject s --body -)"
rep_tid="$(xr "$tok/ci-kickoff" --tool mail --stdin hi -- send --from @ci-kickoff --to @x --to @y --cc @z --cc @w --subject s --body - >/dev/null; rjson stdout | tr -d '\n')"
check "repeated --to/--cc pass through and accumulate" "To: @x, @y|Cc: @z, @w" \
    "$("$mail" show "$rep_tid" | grep -E '^(To|Cc):' | paste -sd'|')"
check "--from=@operator form: 403" "403" \
    "$(xr "$tok/ci-kickoff" --tool mail --stdin hi -- send --from=@operator --to @x --subject s --body -)"

printf '== 4. flag and unflag ==\n'

flag_file="$FORK_SANDBOX_MAIL_ROOT/.postmaster/needs-operator/$seed"
check "a client runs flag: 403" "403" "$(xr "$tok/ci-kickoff" --tool postmaster -- flag "$seed" why)"
check "a client runs unflag: 403" "403" "$(xr "$tok/ci-kickoff" --tool postmaster -- unflag "$seed")"
check "a reader with every other cap still gets 403 on flag" "403" "$(xr "$tok/reader" --tool postmaster -- flag "$seed")"
check "no flag file after the refusals" "0" "$([[ -e "$flag_file" ]] && echo 1 || echo 0)"
check "the operator runs flag: 200" "200" "$(xr "$tok/laptop" --tool postmaster -- flag "$seed" "stuck on CI")"
check "the operator's flag: rc 0" "0" "$(rjson rc)"
check "the flag file appears" "stuck on CI" "$(cat "$flag_file" 2>/dev/null)"
check "a client cannot clear it" "403" "$(xr "$tok/ci-kickoff" --tool postmaster -- unflag "$seed")"
check "the flag file is still there" "1" "$([[ -e "$flag_file" ]] && echo 1 || echo 0)"
seed_msgs="$(find "$FORK_SANDBOX_MAIL_ROOT/threads/$seed" -name '*.msg' | wc -l)"
seed_id="$(cd "$FORK_SANDBOX_MAIL_ROOT/threads/$seed" && grep -h -m1 '^Message-ID: ' -- *.msg | tail -n 1 | sed 's/^Message-ID: //')"
check "a client replies into the flagged thread: 200, the verb runs" "0" \
    "$(xr "$tok/ci-kickoff" --tool mail --stdin hi -- reply --from @ci-kickoff --reply-to "$seed_id" --body - >/dev/null; rjson rc)"
check "the reply landed in the flagged thread" "$(( seed_msgs + 1 ))" \
    "$(find "$FORK_SANDBOX_MAIL_ROOT/threads/$seed" -name '*.msg' | wc -l)"
check "no postmaster is running here, so the flag file is untouched" "stuck on CI" "$(cat "$flag_file" 2>/dev/null)"
check "the operator runs unflag: rc 0" "0" "$(xr "$tok/laptop" --tool postmaster -- unflag "$seed" >/dev/null; rjson rc)"
check "the flag file clears" "0" "$([[ -e "$flag_file" ]] && echo 1 || echo 0)"
check "flag with no thread id: 400" "400" "$(xr "$tok/laptop" --tool postmaster -- flag)"
check "flag with three arguments: 400" "400" "$(xr "$tok/laptop" --tool postmaster -- flag a b c)"

printf '== 5. caps ==\n'

check "no caps: show is 403" "403" "$(xr "$tok/bot" --tool mail -- show "$seed")"
check "no caps: list is 403" "403" "$(xr "$tok/bot" --tool mail -- list)"
check "no caps: tree is 403" "403" "$(xr "$tok/bot" --tool mail -- tree "$seed")"
check "no caps: inbox is 403" "403" "$(xr "$tok/bot" --tool mail -- inbox bob)"
check "no caps: export is 403" "403" "$(xr "$tok/bot" --tool mail -- export "$seed" --json)"
check "no caps: postmaster status is 403" "403" "$(xr "$tok/bot" --tool postmaster -- status)"
check "no caps: send --from @bot is 200" "200" \
    "$(xr "$tok/bot" --tool mail --stdin hi -- send --from @bot --to @x --subject s --body -)"
check "no caps: that send ran: rc 0" "0" "$(rjson rc)"
check "read cap: show is 200" "200" "$(xr "$tok/ci-kickoff" --tool mail -- show "$seed")"
check "read cap: show is rc 0" "0" "$(rjson rc)"
check "read cap: export is 200" "200" "$(xr "$tok/ci-kickoff" --tool mail -- export "$seed" --json)"
check "read cap: status --thread --json is 200" "200" \
    "$(xr "$tok/ci-kickoff" --tool postmaster -- status --thread "$seed" --json)"
check "read cap: status --thread --json is rc 0" "0" "$(rjson rc)"
check "grant cap: grant --allow-namespace with a probe: rc 0" "0" \
    "$(xr "$tok/ci-kickoff" --tool mail -- grant "$seed" --allow-namespace preview-pr-7 --reach-probe svc.preview-pr-7:80 >/dev/null; rjson rc)"
check "the grant file was written" "1" \
    "$([[ -f "$FORK_SANDBOX_MAIL_ROOT/.postmaster/grants/$seed.env" ]] && echo 1 || echo 0)"
check "grant --show with read: 200" "200" "$(xr "$tok/ci-kickoff" --tool mail -- grant "$seed" --show)"
check "no caps: grant is 403" "403" "$(xr "$tok/bot" --tool mail -- grant "$seed" --allow-namespace x)"
check "no caps: grant --show is 403 (no read)" "403" "$(xr "$tok/bot" --tool mail -- grant "$seed" --show)"
check "read only: grant --clear is 403" "403" "$(xr "$tok/reader" --tool mail -- grant "$seed" --clear)"
check "read only: grant --show --clear is 403 (needs grant too)" "403" \
    "$(xr "$tok/reader" --tool mail -- grant "$seed" --show --clear)"
check "read only: send with a grant flag is 403 (needs grant)" "403" \
    "$(xr "$tok/reader" --tool mail --stdin hi -- send --from @reader --to @x --subject s --body - --allow-namespace x)"
check "grant cap: send with a grant flag is 200" "200" \
    "$(xr "$tok/ci-kickoff" --tool mail --stdin hi -- send --from @ci-kickoff --to @x --subject s --body - --allow-namespace preview-pr-7 --reach-probe svc.preview-pr-7:80)"
check "grant cap: that send ran: rc 0" "0" "$(rjson rc)"
check "read only: send with --host-alias is 403 (needs grant)" "403" \
    "$(xr "$tok/reader" --tool mail --stdin hi -- send --from @reader --to @x --subject s --body - --host-alias 192.0.2.1=a.example.com)"
check "grant cap: repeated grant --host-alias: rc 0" "0" \
    "$(xr "$tok/ci-kickoff" --tool mail -- grant "$seed" --host-alias 192.0.2.1=a.example.com --host-alias 192.0.2.2=b.example.com >/dev/null; rjson rc)"
check "grant cap: the grant file carries both HOST_ALIAS= lines" \
    "$(printf 'HOST_ALIAS=192.0.2.1=a.example.com\nHOST_ALIAS=192.0.2.2=b.example.com')" \
    "$(cat "$FORK_SANDBOX_MAIL_ROOT/.postmaster/grants/$seed.env" 2>/dev/null)"
check "read only: send with --seat-resources is 403 (needs grant)" "403" \
    "$(xr "$tok/reader" --tool mail --stdin hi -- send --from @reader --to @x --subject s --body - --seat-resources core=cpu=1)"
check "read only: grant --seat-resources is 403 (needs grant)" "403" \
    "$(xr "$tok/reader" --tool mail -- grant "$seed" --seat-resources core=cpu=1)"
check "grant cap: repeated grant --seat-resources: rc 0" "0" \
    "$(xr "$tok/ci-kickoff" --tool mail -- grant "$seed" --seat-resources core=cpu=2,memory=4Gi --seat-resources review=memory=6Gi >/dev/null; rjson rc)"
check "grant cap: the grant file carries both SEAT_RESOURCES= lines" \
    "$(printf 'SEAT_RESOURCES=core=cpu=2,memory=4Gi\nSEAT_RESOURCES=review=memory=6Gi')" \
    "$(cat "$FORK_SANDBOX_MAIL_ROOT/.postmaster/grants/$seed.env" 2>/dev/null)"
check "grant cap: grant --context-secret: rc 0" "0" \
    "$(xr "$tok/ci-kickoff" --tool mail -- grant "$seed" --context-secret preview-ctx >/dev/null; rjson rc)"
check "grant cap: the grant file carries CONTEXT_SECRET=preview-ctx" "CONTEXT_SECRET=preview-ctx" \
    "$(cat "$FORK_SANDBOX_MAIL_ROOT/.postmaster/grants/$seed.env" 2>/dev/null)"
check "grant cap: grant --show --json carries context_secret" "1" \
    "$(xr "$tok/ci-kickoff" --tool mail -- grant "$seed" --show --json >/dev/null; rjson stdout | grep -c '"context_secret": "preview-ctx"')"
check "the operator clears the secret grant: rc 0" "0" \
    "$(xr "$tok/laptop" --tool mail -- grant "$seed" --clear >/dev/null; rjson rc)"
check "no caps: grant --context-secret is 403" "403" \
    "$(xr "$tok/bot" --tool mail -- grant "$seed" --context-secret preview-ctx)"
check "no caps: the refused grant wrote nothing" "0" \
    "$([[ -f "$FORK_SANDBOX_MAIL_ROOT/.postmaster/grants/$seed.env" ]] && echo 1 || echo 0)"
check "read only: send with --context-secret is 403 (needs grant)" "403" \
    "$(xr "$tok/reader" --tool mail --stdin hi -- send --from @reader --to @x --subject s --body - --context-secret preview-ctx)"
cs_threads_before="$(find "$FORK_SANDBOX_MAIL_ROOT/threads" -maxdepth 1 -type d | wc -l)"
check "no caps: send with --context-secret is 403" "403" \
    "$(xr "$tok/bot" --tool mail --stdin hi -- send --from @bot --to @x --subject s --body - --context-secret preview-ctx)"
check "no caps: the refused send created no thread" "$cs_threads_before" \
    "$(find "$FORK_SANDBOX_MAIL_ROOT/threads" -maxdepth 1 -type d | wc -l)"
check "grant cap: send with --context-secret is 200" "200" \
    "$(xr "$tok/ci-kickoff" --tool mail --stdin hi -- send --from @ci-kickoff --to @x --subject s --body - --context-secret preview-ctx)"
check "grant cap: that send ran: rc 0" "0" "$(rjson rc)"
cs_send_tid="$(rjson stdout | tr -d '\n')"
check "grant cap: that send wrote CONTEXT_SECRET=preview-ctx" "CONTEXT_SECRET=preview-ctx" \
    "$(cat "$FORK_SANDBOX_MAIL_ROOT/.postmaster/grants/$cs_send_tid.env" 2>/dev/null)"
check "grant cap: a reserved Secret name passes the allowlist, check-grant refuses (rc 2)" "2" \
    "$(xr "$tok/ci-kickoff" --tool mail -- grant "$seed" --context-secret fork-sandbox-upstream-key >/dev/null; rjson rc)"
check "grant cap: a repeated --context-secret: 400" "400" \
    "$(xr "$tok/ci-kickoff" --tool mail -- grant "$seed" --context-secret a --context-secret b)"
check "the operator clears the grant: rc 0" "0" \
    "$(xr "$tok/laptop" --tool mail -- grant "$seed" --clear >/dev/null; rjson rc)"

printf '== 6. seen ==\n'

check "seen: a client marks its own name: 200" "200" \
    "$(xr "$tok/reader" --tool mail -- seen reader "$seed")"
check "seen: that ran: rc 0" "0" "$(rjson rc)"
check "seen: the mark was written" "$seed" "$(cat "$FORK_SANDBOX_MAIL_ROOT/agents/reader/seen" 2>/dev/null)"
check "seen: another name: 403" "403" "$(xr "$tok/reader" --tool mail -- seen someone-else "$seed")"
check "seen: without the cap: 403" "403" "$(xr "$tok/ci-kickoff" --tool mail -- seen ci-kickoff "$seed")"
check "seen: no message id: passes the allowlist, MAIL refuses (rc 1)" "1" \
    "$(xr "$tok/reader" --tool mail -- seen reader >/dev/null; rjson rc)"
check "seen: no arguments at all: 400" "400" "$(xr "$tok/reader" --tool mail -- seen)"

printf '== 7. the allowlist ==\n'

check "--context-ro on send: 403" "403" \
    "$(xr "$tok/ci-kickoff" --tool mail --stdin hi -- send --from @ci-kickoff --to @x --subject s --body - --context-ro /tmp)"
contains "--context-ro on send: says why" "$(rjson error)" "a host path has no meaning over the API"
check "--context-ro on send: 403 even for the operator" "403" \
    "$(xr "$tok/laptop" --tool mail --stdin hi -- send --from @operator --to @x --subject s --body - --context-ro /tmp)"
check "--context-ro on grant: 403" "403" \
    "$(xr "$tok/laptop" --tool mail -- grant "$seed" --context-ro /tmp)"
check "--services-env on send: 403 even for the operator" "403" \
    "$(xr "$tok/laptop" --tool mail --stdin hi -- send --from @operator --to @x --subject s --body - --services-env K=v)"
contains "--services-env on send: says why" "$(rjson error)" "a cluster seat runs no services hook"
check "an unknown verb (deliver): 403" "403" "$(xr "$tok/laptop" --tool postmaster -- deliver)"
contains "an unknown verb: names it" "$(rjson error)" "deliver"
check "an unknown mail verb: 403" "403" "$(xr "$tok/laptop" --tool mail -- deliver)"
check "an unknown flag: 403" "403" "$(xr "$tok/laptop" --tool mail -- list --verbose)"
contains "an unknown flag: names it" "$(rjson error)" "--verbose"
check "--help: 403" "403" "$(xr "$tok/laptop" --tool mail -- list --help)"
check "an abbreviated flag: 403" "403" "$(xr "$tok/laptop" --tool mail -- inbox bob --al)"
check "a combined short flag: 403" "403" "$(xr "$tok/laptop" --tool mail -- inbox bob -a)"
check "an unknown tool: 403" "403" "$(xr "$tok/laptop" --tool sh -- -c id)"
check "a missing tool: 400" "400" "$(xr "$tok/laptop" --raw '{"argv":["list"]}')"
check "a flag with no value: 400" "400" "$(xr "$tok/laptop" --tool mail -- send --from)"
check "a repeated single-value flag: 400" "400" \
    "$(xr "$tok/laptop" --tool mail --stdin hi -- send --from @a --from @b --to @x --subject s --body -)"
check "a wrong positional count: 400" "400" "$(xr "$tok/laptop" --tool mail -- show)"
check "--body /etc/passwd sent raw: 400" "400" \
    "$(xr "$tok/ci-kickoff" --tool mail -- send --from @ci-kickoff --to @x --subject s --body /etc/passwd)"
check "--attach ../x sent raw: 400" "400" \
    "$(echo x > "$work/x"; xr "$tok/ci-kickoff" --tool mail --stdin hi --file ../x="$work/x" -- send --from @ci-kickoff --to @x --subject s --body - --attach ../x)"
check "--attach .hidden: 400" "400" \
    "$(xr "$tok/ci-kickoff" --tool mail --stdin hi --file .hidden="$work/x" -- send --from @ci-kickoff --to @x --subject s --body - --attach .hidden)"
check "--attach of a file that was not uploaded: 400" "400" \
    "$(xr "$tok/ci-kickoff" --tool mail --stdin hi -- send --from @ci-kickoff --to @x --subject s --body - --attach nothing.bin)"
check "an unreferenced files key: 400" "400" \
    "$(xr "$tok/ci-kickoff" --tool mail --stdin hi --file stray.bin="$work/x" -- send --from @ci-kickoff --to @x --subject s --body -)"
check "a NUL in argv: 400" "400" \
    "$(xr "$tok/laptop" --raw '{"tool":"mail","argv":["show","a\u0000b"]}')"
check "malformed JSON: 400" "400" "$(xr "$tok/laptop" --raw '{"tool":')"
check "a JSON array body: 400" "400" "$(xr "$tok/laptop" --raw '[]')"
check "an unknown request key: 400" "400" "$(xr "$tok/laptop" --raw '{"tool":"mail","argv":["list"],"env":{}}')"
check "argv that is not a list of strings: 400" "400" "$(xr "$tok/laptop" --raw '{"tool":"mail","argv":["show",1]}')"
check "bad base64 stdin: 400" "400" "$(xr "$tok/laptop" --raw '{"tool":"mail","argv":["list"],"stdin_b64":"@@@"}')"
check "a flag-shaped positional: 403" "403" "$(xr "$tok/laptop" --tool mail -- show -x)"

printf '== 8. sizes ==\n'

head -c 5242880 /dev/zero > "$work/big.bin"
check "a 5 MiB attachment: 413" "413" \
    "$(xr "$tok/ci-kickoff" --tool mail --stdin hi --file big.bin="$work/big.bin" -- send --from @ci-kickoff --to @x --subject s --body - --attach big.bin)"
check "Content-Length above 24 MiB: 413 without the body" "413" \
    "$(xr "$tok/laptop" --tool mail --claim-length 25165825 -- list)"
check "no Content-Length: 411" "411" "$(xr "$tok/laptop" --tool mail --no-length -- list)"
check "a bad Content-Length: 400" "400" "$(xr "$tok/laptop" --tool mail --claim-length abc -- list)"
check "an unauthenticated oversize claim: 401, not 413" "401" \
    "$(xr - --tool mail --claim-length 25165825 -- list)"
head -c 4194305 /dev/zero | tr '\0' a > "$work/stdin.big"
check "stdin over 4 MiB: 413" "413" \
    "$(xr "$tok/ci-kickoff" --tool mail --stdin-file "$work/stdin.big" -- send --from @ci-kickoff --to @x --subject s --body -)"
many_files=()
many_argv=(send --from @ci-kickoff --to @x --subject s --body -)
for i in $(seq 201); do
    echo "$i" > "$work/f$i"
    many_files+=(--file "f$i=$work/f$i")
    many_argv+=(--attach "f$i")
done
check "201 attachments: 200" "200" \
    "$(xr "$tok/ci-kickoff" --tool mail --stdin hi "${many_files[@]}" -- "${many_argv[@]}")"
for i in $(seq 202 257); do
    echo "$i" > "$work/f$i"
    many_files+=(--file "f$i=$work/f$i")
    many_argv+=(--attach "f$i")
done
check "257 attachments: 413" "413" \
    "$(xr "$tok/ci-kickoff" --tool mail --stdin hi "${many_files[@]}" -- "${many_argv[@]}")"

printf '== 2. the client shim: send with a body file and an attachment ==\n'

# One shim call as one identity. The URL and token file come from the
# environment, as in CI.
as_() {
    local who="$1"; shift
    FORK_SANDBOX_MAIL_API_URL="http://$listen" \
        FORK_SANDBOX_MAIL_API_TOKEN_FILE="$tok/$who" "$disp" "$@"
}

printf 'line one\nBODY-SENTINEL-4471\n\nlast line, no newline' > "$work/body.txt"
printf 'a\0b\377\n---\r\nPATCH-SENTINEL\n' > "$work/patch.diff"
tid="$(as_ ci-kickoff mail --remote send --from @ci-kickoff --to @reviewer \
    --subject "kickoff" --body "$work/body.txt" --attach "$work/patch.diff" 2>"$work/send.err")"
rc=$?
check "shim send: rc 0" "0" "$rc"
check "shim send: the thread id is on stdout" "1" "$([[ "$tid" =~ ^[0-9a-f][0-9a-f-]{7,63}$ ]] && echo 1 || echo 0)"
contains "shim send: the local 'sent' line is on stderr" "$(cat "$work/send.err")" "sent"
shown="$("$mail" show "$tid")"
contains "the local mail show has the body" "$shown" "BODY-SENTINEL-4471"
contains "the local mail show has the sender" "$shown" "From: @ci-kickoff"
check "the attachment is byte-exact" "0" \
    "$(cmp -s "$work/patch.diff" "$FORK_SANDBOX_MAIL_ROOT/threads/$tid/attachments/patch.diff"; echo $?)"
body_out="$("$mail" export "$tid" --json | python3 -c 'import json,sys; print(json.dumps(json.load(sys.stdin)["messages"][0]["body"]))')"
check "the stored body is the file, verbatim" \
    "$(python3 -c 'import json,sys; print(json.dumps(open(sys.argv[1]).read()))' "$work/body.txt")" "$body_out"

tid2="$(printf 'from stdin\n' | as_ ci-kickoff mail --remote send --from @ci-kickoff --to @reviewer --subject "two" --body - 2>/dev/null)"
check "shim send with --body -: stdin is the body" "1" \
    "$([[ "$("$mail" show "$tid2")" == *'from stdin'* ]] && echo 1 || echo 0)"
reply_out="$(printf 'a reply\n' | as_ ci-kickoff mail --remote reply --from @ci-kickoff --reply-to "$tid" --body - 2>&1)"
check "shim reply: rc 0" "0" "$?"
contains "shim reply: the reply landed in the thread" "$("$mail" tree "$tid")" "@ci-kickoff"
lacks "shim reply: no error text" "$reply_out" "Error"

printf '== shim: exit codes, refusals and config ==\n'

head -c 5242880 /dev/zero > "$work/big.bin"
as_ ci-kickoff mail --remote send --from @ci-kickoff --to @reviewer --subject big \
    --body "$work/body.txt" --attach "$work/big.bin" > /dev/null 2> "$work/err"
check "shim: an oversize upload exits 2" "2" "$?"
contains "shim: an oversize upload prints the HTTP line" "$(cat "$work/err")" "fork-sandbox mail --remote: HTTP 413:"

mkdir -p "$work/other"; cp "$work/patch.diff" "$work/other/patch.diff"
threads_before="$(find "$FORK_SANDBOX_MAIL_ROOT/threads" -mindepth 1 -maxdepth 1 | wc -l)"
as_ ci-kickoff mail --remote send --from @ci-kickoff --to @reviewer --subject dup \
    --body "$work/body.txt" --attach "$work/patch.diff" --attach "$work/other/patch.diff" > /dev/null 2> "$work/err"
check "shim: two attachments with one basename: rc 2" "2" "$?"
contains "shim: ... refused locally, naming the basename" "$(cat "$work/err")" "patch.diff"
check "shim: ... and nothing was sent" "$threads_before" "$(find "$FORK_SANDBOX_MAIL_ROOT/threads" -mindepth 1 -maxdepth 1 | wc -l)"

as_ ci-kickoff mail --remote send --from @ci-kickoff --to @reviewer --subject s \
    --body "$work/no-such-file" > "$work/out" 2> "$work/err"
shim_rc=$?
"$mail" send --from @ci-kickoff --to @reviewer --subject s --body "$work/no-such-file" > "$work/lout" 2> "$work/lerr"
local_rc=$?
check "shim: a missing body file has the local rc" "$local_rc" "$shim_rc"
check "shim: a missing body file has the local message" "$(cat "$work/lerr")" "$(cat "$work/err")"

as_ ci-kickoff mail --remote send --from @operator --to @x --subject s --body - <<< hi > "$work/out" 2> "$work/err"
check "shim: a 403 exits 2" "2" "$?"
check "shim: a 403 prints one HTTP line" "1" "$(wc -l < "$work/err")"
contains "shim: a 403 names the code" "$(cat "$work/err")" "fork-sandbox mail --remote: HTTP 403: "
check "shim: a 403 prints nothing on stdout" "0" "$(wc -c < "$work/out")"

as_ wrong mail --remote list > /dev/null 2> "$work/err"
check "shim: a wrong token exits 2" "2" "$?"
check "shim: a wrong token: the message" "fork-sandbox mail --remote: HTTP 401: missing or bad token" "$(cat "$work/err")"
as_ ci-kickoff postmaster --remote flag "$tid" > /dev/null 2> "$work/err"
check "shim: postmaster flag as a client exits 2" "2" "$?"
contains "shim: postmaster flag as a client: the message" "$(cat "$work/err")" "fork-sandbox postmaster --remote: HTTP 403: "
as_ laptop postmaster --remote flag "$tid" "by shim" > /dev/null 2>&1
check "shim: postmaster flag as the operator: rc 0" "0" "$?"
check "shim: ... and the flag file is there" "by shim" "$(cat "$FORK_SANDBOX_MAIL_ROOT/.postmaster/needs-operator/$tid")"
as_ laptop postmaster --remote unflag "$tid" > /dev/null 2>&1
check "shim: postmaster unflag as the operator: rc 0" "0" "$?"

FORK_SANDBOX_MAIL_API_RETRY_SECONDS=0 FORK_SANDBOX_MAIL_API_URL="http://127.0.0.1:1" FORK_SANDBOX_MAIL_API_TOKEN_FILE="$tok/laptop" \
    "$disp" mail --remote list > /dev/null 2> "$work/err"
check "shim: a connection failure exits 2" "2" "$?"
check "shim: a connection failure is one line" "1" "$(wc -l < "$work/err")"
contains "shim: a connection failure names the tool" "$(cat "$work/err")" "fork-sandbox mail --remote: cannot reach http://127.0.0.1:1"

check "shim: an http proxy in the environment is ignored" "0" \
    "$(http_proxy=http://127.0.0.1:1 HTTP_PROXY=http://127.0.0.1:1 as_ laptop mail --remote list > /dev/null 2>&1; echo $?)"

# Config: the environment first, else k8s.env; never sourced.
# shellcheck disable=SC2016  # the $( ) is the point: it must stay literal
printf 'K8S_MAIL_API_URL=http://%s\nK8S_MAIL_API_TOKEN_FILE=%s\nK8S_OTHER=$(touch %s/sourced)\n' \
    "$listen" "$tok/laptop" "$work" > "$FORK_SANDBOX_CONFIG_DIR/k8s.env"
check "shim: config from k8s.env" "0" "$("$disp" mail --remote list > /dev/null 2>&1; echo $?)"
check "shim: k8s.env is not sourced" "0" "$([[ -e "$work/sourced" ]] && echo 1 || echo 0)"
check "shim: the environment beats k8s.env" "2" \
    "$(FORK_SANDBOX_MAIL_API_TOKEN_FILE="$tok/wrong" "$disp" mail --remote list > /dev/null 2>&1; echo $?)"
rm -f "$FORK_SANDBOX_CONFIG_DIR/k8s.env"

"$disp" mail --remote list > /dev/null 2> "$work/err"
check "shim: no URL exits 2" "2" "$?"
contains "shim: no URL names FORK_SANDBOX_MAIL_API_URL" "$(cat "$work/err")" "FORK_SANDBOX_MAIL_API_URL"
contains "shim: no URL names K8S_MAIL_API_URL" "$(cat "$work/err")" "K8S_MAIL_API_URL"
check "shim: no URL is one line" "1" "$(wc -l < "$work/err")"
FORK_SANDBOX_MAIL_API_URL="http://$listen" "$disp" mail --remote list > /dev/null 2> "$work/err"
check "shim: no token file exits 2" "2" "$?"
contains "shim: no token file names FORK_SANDBOX_MAIL_API_TOKEN_FILE" "$(cat "$work/err")" "FORK_SANDBOX_MAIL_API_TOKEN_FILE"
contains "shim: no token file names K8S_MAIL_API_TOKEN_FILE" "$(cat "$work/err")" "K8S_MAIL_API_TOKEN_FILE"
: > "$work/empty-token"
FORK_SANDBOX_MAIL_API_URL="http://$listen" FORK_SANDBOX_MAIL_API_TOKEN_FILE="$work/empty-token" \
    "$disp" mail --remote list > /dev/null 2> "$work/err"
check "shim: an empty token file exits 2" "2" "$?"
FORK_SANDBOX_MAIL_API_URL="http://$listen" FORK_SANDBOX_MAIL_API_TOKEN_FILE="$work/missing-token" \
    "$disp" mail --remote list > /dev/null 2> "$work/err"
check "shim: an unreadable token file exits 2" "2" "$?"

# --remote is checked before a local store or local state is made, and it is
# only special as the first argument.
none_root="$work/no-local-root"
FORK_SANDBOX_MAIL_ROOT="$none_root" "$disp" mail --remote list > /dev/null 2>&1
check "shim: mail --remote makes no local store" "0" "$([[ -e "$none_root" ]] && echo 1 || echo 0)"
FORK_SANDBOX_MAIL_ROOT="$none_root" "$disp" postmaster --remote status > /dev/null 2>&1
check "shim: postmaster --remote makes no local state" "0" "$([[ -e "$none_root" ]] && echo 1 || echo 0)"
out="$(FORK_SANDBOX_MAIL_API_URL="http://127.0.0.1:1" FORK_SANDBOX_MAIL_API_TOKEN_FILE="$tok/laptop" \
    "$mail" show --remote 2>&1)"
lacks "shim: --remote after the verb is not special" "$out" "cannot reach"
out="$(as_ laptop mail --remote --help 2>&1)"; rc=$?
check "shim: --remote --help prints the client usage" "0" "$rc"
contains "shim: --remote --help names the tool" "$out" "mail|postmaster"
check "shim: the scripts run --remote directly too (mail)" "0" \
    "$(FORK_SANDBOX_MAIL_API_URL="http://$listen" FORK_SANDBOX_MAIL_API_TOKEN_FILE="$tok/laptop" "$mail" --remote list > /dev/null 2>&1; echo $?)"
check "shim: the scripts run --remote directly too (postmaster)" "0" \
    "$(FORK_SANDBOX_MAIL_API_URL="http://$listen" FORK_SANDBOX_MAIL_API_TOKEN_FILE="$tok/laptop" "$pm" --remote status > /dev/null 2>&1; echo $?)"

printf '== 9. rc passthrough ==\n'

bad_id="00000000-0000-4000-8000-000000000000"
as_ ci-kickoff mail --remote show "$bad_id" > "$work/out" 2> "$work/err"
shim_rc=$?
"$mail" show "$bad_id" > "$work/lout" 2> "$work/lerr"
local_rc=$?
check "rc passthrough: a well-formed but nonexistent id: same rc" "$local_rc" "$shim_rc"
check "rc passthrough: a well-formed but nonexistent id: same stderr" "$(cat "$work/lerr")" "$(cat "$work/err")"
check "rc passthrough: a well-formed but nonexistent id: same stdout" "$(cat "$work/lout")" "$(cat "$work/out")"

malformed_id="not_an_id"
as_ ci-kickoff mail --remote show "$malformed_id" > "$work/out" 2> "$work/err"
shim_rc=$?
"$mail" show "$malformed_id" > "$work/lout" 2> "$work/lerr"
local_rc=$?
check "rc passthrough: a malformed id: same rc" "$local_rc" "$shim_rc"
check "rc passthrough: a malformed id: same stderr" "$(cat "$work/lerr")" "$(cat "$work/err")"

shim_cs_tid="$(as_ ci-kickoff mail --remote send --from @ci-kickoff --to @reviewer \
    --subject "with secret" --body "$work/body.txt" --context-secret preview-ctx 2>"$work/send.err")"
check "shim send --context-secret: rc 0" "0" "$?"
check "shim send --context-secret: the grant file carries the flag" "CONTEXT_SECRET=preview-ctx" \
    "$(cat "$FORK_SANDBOX_MAIL_ROOT/.postmaster/grants/$shim_cs_tid.env" 2>/dev/null)"
as_ reader mail --remote send --from @reader --to @reviewer --subject "no cap" \
    --body "$work/body.txt" --context-secret preview-ctx >/dev/null 2>"$work/err"
check "shim send --context-secret without the grant cap: exit 2" "2" "$?"
contains "shim send --context-secret without the grant cap: HTTP 403" "$(cat "$work/err")" "HTTP 403"

printf '== 10. byte-exact json views through the shim ==\n'

as_ ci-kickoff mail --remote export "$tid" --json > "$work/shim-export.json" 2> "$work/shim-export.err"
check "shim export --json: rc 0" "0" "$?"
"$mail" export "$tid" --json > "$work/local-export.json" 2> "$work/local-export.err"
check "local export --json: rc 0" "0" "$?"
check "export --json: byte-exact via shim" "0" \
    "$(cmp -s "$work/local-export.json" "$work/shim-export.json"; echo $?)"

as_ ci-kickoff postmaster --remote status --thread "$tid" --json > "$work/shim-status.json" 2> "$work/shim-status.err"
check "shim status --thread --json: rc 0" "0" "$?"
"$pm" status --thread "$tid" --json > "$work/local-status.json" 2> "$work/local-status.err"
check "local status --thread --json: rc 0" "0" "$?"
check "status --thread --json: byte-exact via shim" "0" \
    "$(cmp -s "$work/local-status.json" "$work/shim-status.json"; echo $?)"

as_ ci-kickoff mail --remote show "$tid" > "$work/shim-show.out" 2> "$work/shim-show.err"
check "shim show: rc 0" "0" "$?"
"$mail" show "$tid" > "$work/local-show.out" 2> "$work/local-show.err"
check "local show: rc 0" "0" "$?"
check "mail show: byte-exact via shim" "0" \
    "$(cmp -s "$work/local-show.out" "$work/shim-show.out"; echo $?)"

printf '== 11. review-target: the target cap, and header refusal ==\n'

rt_branch="main"
rt_sha="$(printf 'a%.0s' $(seq 40))"

out="$(xr "$tok/targeter" --tool mail --stdin hi -- send --from @targeter --to @x --subject rt --body - --review-target "$rt_branch:$rt_sha")"
check "target cap: send --review-target: 200" "200" "$out"
check "target cap: that send ran: rc 0" "0" "$(rjson rc)"
rt_tid="$(rjson stdout | tr -d '\n')"
check "target cap: a review-target state file appears" "1" \
    "$([[ -f "$FORK_SANDBOX_MAIL_ROOT/.postmaster/review-target/$rt_tid.env" ]] && echo 1 || echo 0)"
check "review-target state: BRANCH" "BRANCH=$rt_branch" \
    "$(grep '^BRANCH=' "$FORK_SANDBOX_MAIL_ROOT/.postmaster/review-target/$rt_tid.env")"
check "review-target state: VERSION=1" "VERSION=1" \
    "$(grep '^VERSION=' "$FORK_SANDBOX_MAIL_ROOT/.postmaster/review-target/$rt_tid.env")"
shown_rt="$("$mail" show "$rt_tid")"
contains "the setter message carries X-Review-Target-Set" "$shown_rt" "X-Review-Target-Set: $rt_branch $rt_sha"
contains "the setter message also carries plain X-Review-Target" "$shown_rt" "X-Review-Target: $rt_branch $rt_sha"
contains "the setter message carries X-Version: 1" "$shown_rt" "X-Version: 1"

threads_before_rt="$(find "$FORK_SANDBOX_MAIL_ROOT/threads" -mindepth 1 -maxdepth 1 | wc -l)"
check "no target cap: send --review-target: 403" "403" \
    "$(xr "$tok/bot" --tool mail --stdin hi -- send --from @bot --to @x --subject rt2 --body - --review-target "$rt_branch:$rt_sha")"
check "no target cap: nothing written" "$threads_before_rt" \
    "$(find "$FORK_SANDBOX_MAIL_ROOT/threads" -mindepth 1 -maxdepth 1 | wc -l)"

check "X-Review-Target-Set header refused on send" "403" \
    "$(xr "$tok/ci-kickoff" --tool mail --stdin hi -- send --from @ci-kickoff --to @x --subject h --body - --header "X-Review-Target-Set: $rt_branch $rt_sha")"
contains "... says why" "$(rjson error)" "review-target"
check "x-version header (lowercase name) refused on send" "403" \
    "$(xr "$tok/ci-kickoff" --tool mail --stdin hi -- send --from @ci-kickoff --to @x --subject h --body - --header "x-version: 3")"
check "X-Review-Target header refused on send" "403" \
    "$(xr "$tok/ci-kickoff" --tool mail --stdin hi -- send --from @ci-kickoff --to @x --subject h --body - --header "X-Review-Target: $rt_branch $rt_sha")"
check "X-Review-Target-Set header refused on reply" "403" \
    "$(xr "$tok/ci-kickoff" --tool mail --stdin hi -- reply --from @ci-kickoff --reply-to "$seed" --body - --header "X-Review-Target-Set: $rt_branch $rt_sha")"
check "x-version header (lowercase name) refused on reply" "403" \
    "$(xr "$tok/ci-kickoff" --tool mail --stdin hi -- reply --from @ci-kickoff --reply-to "$seed" --body - --header "x-version: 3")"
check "X-Review-Target header refused on reply" "403" \
    "$(xr "$tok/ci-kickoff" --tool mail --stdin hi -- reply --from @ci-kickoff --reply-to "$seed" --body - --header "X-Review-Target: $rt_branch $rt_sha")"
check "header refusal applies to the operator too" "403" \
    "$(xr "$tok/laptop" --tool mail --stdin hi -- send --from @operator --to @x --subject h --body - --header "X-Version: 1")"
check "an ordinary X-Foo header still passes" "200" \
    "$(xr "$tok/ci-kickoff" --tool mail --stdin hi -- send --from @ci-kickoff --to @x --subject h --body - --header "X-Foo: bar")"
check "... that send ran: rc 0" "0" "$(rjson rc)"

check "--review-target on reply is refused" "403" \
    "$(xr "$tok/targeter" --tool mail --stdin hi -- reply --from @targeter --reply-to "$seed" --body - --review-target "$rt_branch:$rt_sha")"

printf '== 11b. upstream-head: the upstream cap, and header refusal ==\n'

uh_sha="$(printf 'b%.0s' $(seq 40))"
uh_thread_dir="$FORK_SANDBOX_MAIL_ROOT/threads/$rt_tid"
uh_msgs_before="$(find "$uh_thread_dir" -name '*.msg' | wc -l)"

check "no upstream cap: reply --upstream-head: 403" "403" \
    "$(xr "$tok/bot" --tool mail --stdin hi -- reply --from @bot --reply-to "$rt_tid" --body - --upstream-head "feature/x:$uh_sha")"
contains "... says which cap is missing" "$(rjson error)" "'upstream' cap"
check "a target cap alone does not carry upstream: 403" "403" \
    "$(xr "$tok/targeter" --tool mail --stdin hi -- reply --from @targeter --reply-to "$rt_tid" --body - --upstream-head "feature/x:$uh_sha")"
check "no upstream cap: nothing written" "$uh_msgs_before" \
    "$(find "$uh_thread_dir" -name '*.msg' | wc -l)"

check "upstream cap: reply --upstream-head: 200" "200" \
    "$(xr "$tok/upstreamer" --tool mail --stdin hi -- reply --from @upstreamer --reply-to "$rt_tid" --body - --upstream-head "feature/x:$uh_sha")"
check "upstream cap: that reply ran: rc 0" "0" "$(rjson rc)"
uh_id="$(rjson stderr | sed -n 's/.*replied \([0-9a-f-]*\) to .*/\1/p')"
contains "upstream cap: the reply carries X-Upstream-Head" "$("$mail" show "$uh_id")" \
    "X-Upstream-Head: feature/x $uh_sha"
check "operator: reply --upstream-head: 200" "200" \
    "$(xr "$tok/laptop" --tool mail --stdin hi -- reply --from @operator --reply-to "$rt_tid" --body - --upstream-head "feature/x:$uh_sha")"
check "operator: that reply ran: rc 0" "0" "$(rjson rc)"
check "upstream cap does not unlock another verb's flag: send --upstream-head: 403" "403" \
    "$(xr "$tok/upstreamer" --tool mail --stdin hi -- send --from @upstreamer --to @x --subject u --body - --upstream-head "feature/x:$uh_sha")"
check "operator: send --upstream-head is refused too" "403" \
    "$(xr "$tok/laptop" --tool mail --stdin hi -- send --from @operator --to @x --subject u --body - --upstream-head "feature/x:$uh_sha")"
check "upstream cap alone does not allow --from another identity: 403" "403" \
    "$(xr "$tok/upstreamer" --tool mail --stdin hi -- reply --from @bot --reply-to "$rt_tid" --body - --upstream-head "feature/x:$uh_sha")"

uh_msgs_before="$(find "$uh_thread_dir" -name '*.msg' | wc -l)"
check "raw X-Upstream-Head header refused on reply (upstream cap)" "403" \
    "$(xr "$tok/upstreamer" --tool mail --stdin hi -- reply --from @upstreamer --reply-to "$rt_tid" --body - --header "X-Upstream-Head: feature/x $uh_sha")"
contains "... says why" "$(rjson error)" "X-Upstream-Head"
check "raw x-upstream-head header (lowercase) refused on reply" "403" \
    "$(xr "$tok/ci-kickoff" --tool mail --stdin hi -- reply --from @ci-kickoff --reply-to "$rt_tid" --body - --header "x-upstream-head: feature/x $uh_sha")"
check "raw X-Upstream-Head header refused on send" "403" \
    "$(xr "$tok/ci-kickoff" --tool mail --stdin hi -- send --from @ci-kickoff --to @x --subject h --body - --header "X-Upstream-Head: feature/x $uh_sha")"
check "raw X-Upstream-Head header refused for an operator token on reply" "403" \
    "$(xr "$tok/laptop" --tool mail --stdin hi -- reply --from @operator --reply-to "$rt_tid" --body - --header "X-Upstream-Head: feature/x $uh_sha")"
check "raw X-Upstream-Head header refused for an operator token on send" "403" \
    "$(xr "$tok/laptop" --tool mail --stdin hi -- send --from @operator --to @x --subject h --body - --header "X-Upstream-Head: feature/x $uh_sha")"
check "the flag alongside a raw header is refused for an operator" "403" \
    "$(xr "$tok/laptop" --tool mail --stdin hi -- reply --from @operator --reply-to "$rt_tid" --body - --upstream-head "feature/x:$uh_sha" --header "X-Upstream-Head: feature/y $uh_sha")"
check "the refused calls wrote no message" "$uh_msgs_before" \
    "$(find "$uh_thread_dir" -name '*.msg' | wc -l)"

printf '== 11c. upstream-state: same cap as --upstream-head, and header refusal ==\n'

us_msgs_before="$(find "$uh_thread_dir" -name '*.msg' | wc -l)"
check "no upstream cap: reply --upstream-state: 403" "403" \
    "$(xr "$tok/bot" --tool mail --stdin hi -- reply --from @bot --reply-to "$rt_tid" --body - --upstream-state closed)"
contains "... says which cap is missing" "$(rjson error)" "'upstream' cap"
check "a target cap alone does not carry it: 403" "403" \
    "$(xr "$tok/targeter" --tool mail --stdin hi -- reply --from @targeter --reply-to "$rt_tid" --body - --upstream-state closed)"
check "no upstream cap: nothing written" "$us_msgs_before" "$(find "$uh_thread_dir" -name '*.msg' | wc -l)"
check "upstream cap: reply --upstream-state closed: 200" "200" \
    "$(xr "$tok/upstreamer" --tool mail --stdin hi -- reply --from @upstreamer --reply-to "$rt_tid" --body - --upstream-state closed)"
check "upstream cap: that reply ran: rc 0" "0" "$(rjson rc)"
us_id="$(rjson stdout | tr -d '\n')"
contains "upstream cap: the reply carries X-Upstream-State" "$("$mail" show "$us_id")" "X-Upstream-State: closed"
check "upstream cap: --upstream-state with --upstream-head: 200" "200" \
    "$(xr "$tok/upstreamer" --tool mail --stdin hi -- reply --from @upstreamer --reply-to "$rt_tid" --body - --upstream-state open --upstream-head "feature/x:$uh_sha")"
check "operator: reply --upstream-state: 200" "200" \
    "$(xr "$tok/laptop" --tool mail --stdin hi -- reply --from @operator --reply-to "$rt_tid" --body - --upstream-state closed)"
check "upstream cap does not allow --from another identity: 403" "403" \
    "$(xr "$tok/upstreamer" --tool mail --stdin hi -- reply --from @bot --reply-to "$rt_tid" --body - --upstream-state closed)"
check "send --upstream-state: 403 for the upstream cap" "403" \
    "$(xr "$tok/upstreamer" --tool mail --stdin hi -- send --from @upstreamer --to @x --subject u --body - --upstream-state closed)"
check "send --upstream-state: 403 for an operator token too" "403" \
    "$(xr "$tok/laptop" --tool mail --stdin hi -- send --from @operator --to @x --subject u --body - --upstream-state closed)"

us_msgs_before="$(find "$uh_thread_dir" -name '*.msg' | wc -l)"
check "raw X-Upstream-State header refused on reply (upstream cap)" "403" \
    "$(xr "$tok/upstreamer" --tool mail --stdin hi -- reply --from @upstreamer --reply-to "$rt_tid" --body - --header "X-Upstream-State: closed")"
contains "... says why" "$(rjson error)" "X-Upstream-State"
check "raw x-upstream-state header (lowercase) refused on reply" "403" \
    "$(xr "$tok/ci-kickoff" --tool mail --stdin hi -- reply --from @ci-kickoff --reply-to "$rt_tid" --body - --header "x-upstream-state: closed")"
check "raw X-UPSTREAM-STATE header (uppercase) refused on reply" "403" \
    "$(xr "$tok/ci-kickoff" --tool mail --stdin hi -- reply --from @ci-kickoff --reply-to "$rt_tid" --body - --header "X-UPSTREAM-STATE: closed")"
check "raw X-Upstream-State header refused on send" "403" \
    "$(xr "$tok/ci-kickoff" --tool mail --stdin hi -- send --from @ci-kickoff --to @x --subject h --body - --header "X-Upstream-State: closed")"
check "raw X-Upstream-State header refused for an operator token on reply" "403" \
    "$(xr "$tok/laptop" --tool mail --stdin hi -- reply --from @operator --reply-to "$rt_tid" --body - --header "X-Upstream-State: closed")"
check "raw X-Upstream-State header refused for an operator token on send" "403" \
    "$(xr "$tok/laptop" --tool mail --stdin hi -- send --from @operator --to @x --subject h --body - --header "X-Upstream-State: closed")"
check "the flag alongside a raw header is refused for an operator" "403" \
    "$(xr "$tok/laptop" --tool mail --stdin hi -- reply --from @operator --reply-to "$rt_tid" --body - --upstream-state closed --header "X-Upstream-State: open")"
check "the refused calls wrote no message" "$us_msgs_before" "$(find "$uh_thread_dir" -name '*.msg' | wc -l)"

printf '== 11d. send --budget: no cap, never on reply, header refused ==\n'

check "no caps: send --budget 4: 200" "200" \
    "$(xr "$tok/bot" --tool mail --stdin hi -- send --from @bot --to @x --subject b --body - --budget 4)"
check "no caps: that send ran: rc 0" "0" "$(rjson rc)"
bd_tid="$(rjson stdout | tr -d '\n')"
contains "the root carries X-Thread-Budget" "$("$mail" show "$bd_tid")" "X-Thread-Budget: 4"
check "a bad --budget value is mail's own refusal: rc 1" "200" \
    "$(xr "$tok/bot" --tool mail --stdin hi -- send --from @bot --to @x --subject b --body - --budget 0)"
check "... and it ran as a failure" "1" "$(rjson rc)"
check "reply --budget: 403" "403" \
    "$(xr "$tok/bot" --tool mail --stdin hi -- reply --from @bot --reply-to "$bd_tid" --body - --budget 3)"
contains "... the flag is not allowed" "$(rjson error)" "not allowed"
for bd_name in X-Thread-Budget x-thread-budget; do
    for bd_tok in ci-kickoff laptop; do
        bd_from=@ci-kickoff; [[ "$bd_tok" == laptop ]] && bd_from=@operator
        check "raw $bd_name header refused on send ($bd_tok)" "403" \
            "$(xr "$tok/$bd_tok" --tool mail --stdin hi -- send --from "$bd_from" --to @x --subject h --body - --header "$bd_name: 3")"
        contains "... names X-Thread-Budget" "$(rjson error)" "X-Thread-Budget"
        check "raw $bd_name header refused on reply ($bd_tok)" "403" \
            "$(xr "$tok/$bd_tok" --tool mail --stdin hi -- reply --from "$bd_from" --reply-to "$bd_tid" --body - --header "$bd_name: 3")"
    done
done

printf '== 11e. send --no-grant: needs cap grant, never on reply, header refused ==\n'

check "no caps: send --no-grant: 403" "403" \
    "$(xr "$tok/bot" --tool mail --stdin hi -- send --from @bot --to @x --subject n --body - --no-grant)"
contains "... names the 'grant' cap" "$(rjson error)" "'grant' cap"
check "grant cap: send --no-grant: 200" "200" \
    "$(xr "$tok/ci-kickoff" --tool mail --stdin hi -- send --from @ci-kickoff --to @x --subject n --body - --no-grant)"
check "grant cap: that send ran: rc 0" "0" "$(rjson rc)"
ng_tid="$(rjson stdout | tr -d '\n')"
contains "the root carries X-Grant: none" "$("$mail" show "$ng_tid")" "X-Grant: none"
check "operator: send --no-grant: 200" "200" \
    "$(xr "$tok/laptop" --tool mail --stdin hi -- send --from @operator --to @x --subject n --body - --no-grant)"
check "reply --no-grant: 403" "403" \
    "$(xr "$tok/ci-kickoff" --tool mail --stdin hi -- reply --from @ci-kickoff --reply-to "$ng_tid" --body - --no-grant)"
for ng_name in X-Grant x-grant; do
    for ng_tok in ci-kickoff laptop; do
        ng_from=@ci-kickoff; [[ "$ng_tok" == laptop ]] && ng_from=@operator
        check "raw $ng_name header refused on send ($ng_tok)" "403" \
            "$(xr "$tok/$ng_tok" --tool mail --stdin hi -- send --from "$ng_from" --to @x --subject h --body - --header "$ng_name: none")"
        contains "... names X-Grant" "$(rjson error)" "X-Grant"
        check "raw $ng_name header refused on reply ($ng_tok)" "403" \
            "$(xr "$tok/$ng_tok" --tool mail --stdin hi -- reply --from "$ng_from" --reply-to "$ng_tid" --body - --header "$ng_name: none")"
    done
done
ng_threads="$(find "$FORK_SANDBOX_MAIL_ROOT/threads" -maxdepth 1 -type d | wc -l)"
check "--no-grant with grant flags passes the API" "200" \
    "$(xr "$tok/ci-kickoff" --tool mail --stdin hi -- send --from @ci-kickoff --to @x --subject n --body - --no-grant --allow-namespace ns --reach-probe h:80)"
check "... and is mail's own refusal: rc 1" "1" "$(rjson rc)"
check "... which created no thread" "$ng_threads" \
    "$(find "$FORK_SANDBOX_MAIL_ROOT/threads" -maxdepth 1 -type d | wc -l)"

printf '== 11f. send --grant-pending: needs cap grant, never on reply ==\n'

check "no caps: send --grant-pending: 403" "403" \
    "$(xr "$tok/bot" --tool mail --stdin hi -- send --from @bot --to @x --subject n --body - --grant-pending)"
contains "... names the 'grant' cap" "$(rjson error)" "'grant' cap"
check "grant cap: send --grant-pending: 200" "200" \
    "$(xr "$tok/ci-kickoff" --tool mail --stdin hi -- send --from @ci-kickoff --to @x --subject n --body - --grant-pending)"
check "grant cap: that send ran: rc 0" "0" "$(rjson rc)"
gp_tid="$(rjson stdout | tr -d '\n')"
contains "the root carries X-Grant: pending" "$("$mail" show "$gp_tid")" "X-Grant: pending"
check "reply --grant-pending: 403" "403" \
    "$(xr "$tok/ci-kickoff" --tool mail --stdin hi -- reply --from @ci-kickoff --reply-to "$gp_tid" --body - --grant-pending)"
check "--grant-pending with --no-grant passes the API" "200" \
    "$(xr "$tok/ci-kickoff" --tool mail --stdin hi -- send --from @ci-kickoff --to @x --subject n --body - --grant-pending --no-grant)"
check "... and is mail's own refusal: rc 1" "1" "$(rjson rc)"
as_ ci-kickoff mail --remote send --from @ci-kickoff --to @x --subject shim --body - --grant-pending <<< "hi" \
    > "$work/gp-shim.out" 2>/dev/null
check "the shim sends --grant-pending: rc 0" "0" "$?"
contains "... and its root carries X-Grant: pending" "$("$mail" show "$(tr -d '\n' < "$work/gp-shim.out")")" \
    "X-Grant: pending"
check "raw X-Grant: pending header refused on send" "403" \
    "$(xr "$tok/ci-kickoff" --tool mail --stdin hi -- send --from @ci-kickoff --to @x --subject h --body - --header "X-Grant: pending")"

printf '== 12. list --json --header for a read token ==\n'

demo_tid="$(xr "$tok/ci-kickoff" --tool mail --stdin hi -- send --from @ci-kickoff --to @x --subject demo --body - --header "X-Demo-PR: 42" >/dev/null; rjson stdout | tr -d '\n')"
check "list: a demo thread with X-Demo-PR: 42 exists" "1" "$([[ -n "$demo_tid" ]] && echo 1 || echo 0)"
as_ reader mail --remote list --json --header 'X-Demo-PR: 42' > "$work/list.json" 2> "$work/list.err"
check "list: a read token runs list --json --header via the shim: rc 0" "0" "$?"
check "list: the shim returns exactly the filtered array" "$demo_tid" \
    "$(python3 -c 'import json,sys; print(" ".join(t["thread"] for t in json.load(open(sys.argv[1]))))' "$work/list.json")"
"$mail" list --json --header 'X-Demo-PR: 42' > "$work/list-local.json" 2>/dev/null
check "list: byte-exact against the local run" "0" "$(cmp -s "$work/list-local.json" "$work/list.json"; echo $?)"

check "list: a review-target header filter is allowed for a read token" "200" \
    "$(xr "$tok/reader" --tool mail -- list --json --header "X-Review-Target-Set: $rt_branch $rt_sha")"
check "list: ... and it ran: rc 0" "0" "$(rjson rc)"
check "list: ... and it found the review thread" "$rt_tid" \
    "$(rjson stdout | python3 -c 'import json,sys; print(" ".join(t["thread"] for t in json.load(sys.stdin)))')"
check "list: an X-Review-Target filter is allowed too" "200" \
    "$(xr "$tok/reader" --tool mail -- list --json --header "X-Review-Target: $rt_branch $rt_sha")"

check "list: a token without read gets 403 on list --json" "403" "$(xr "$tok/bot" --tool mail -- list --json)"
check "list: a token without read gets 403 on a filtered list" "403" \
    "$(xr "$tok/bot" --tool mail -- list --json --header 'X-Demo-PR: 42')"
check "list: an unknown flag is 403 at the allowlist" "403" "$(xr "$tok/reader" --tool mail -- list --bogus)"
check "list: a positional is 400/403, never run" "1" \
    "$([[ "$(xr "$tok/reader" --tool mail -- list extra)" =~ ^40[03]$ ]] && echo 1 || echo 0)"
check "send --header X-Review-Target-Set is still refused" "403" \
    "$(xr "$tok/ci-kickoff" --tool mail --stdin hi -- send --from @ci-kickoff --to @x --subject h --body - --header "X-Review-Target-Set: x y")"

printf '== 14. retries and idempotency ==\n'

# A second server on a port the test picks, so it can be stopped and started
# again at the same address. It shares the store and the tokens file.
free_port() {
    python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])'
}
nthreads() { find "$FORK_SANDBOX_MAIL_ROOT/threads" -mindepth 1 -maxdepth 1 | wc -l; }
idem_dir="$FORK_SANDBOX_MAIL_ROOT/.postmaster/api-idempotency"
idem_files() { find "$idem_dir" -type f -name '*.json' 2>/dev/null | wc -l; }

pport="$(free_port)"
second_pid=""
start_second() {
    "$api" serve --tokens "$tokens_file" --listen "127.0.0.1:$pport" 2>> "$work/second.log" &
    second_pid=$!
    extra_pids+=("$second_pid")
    local _
    for _ in $(seq 100); do
        python3 -c 'import socket,sys; socket.create_connection(("127.0.0.1", int(sys.argv[1])), 1)' "$pport" 2>/dev/null && return 0
        sleep 0.1
    done
    return 1
}
stop_second() { kill "$second_pid" 2>/dev/null; wait "$second_pid" 2>/dev/null; }
start_second
check "the second server is up" "0" "$(python3 -c 'import socket,sys; socket.create_connection(("127.0.0.1", int(sys.argv[1])), 1)' "$pport" 2>&1 >/dev/null; echo $?)"

send_argv=(send --from @ci-kickoff --to @reviewer --subject idem --body -)
K1="key-one-0123456789abcdef"

printf -- '-- server: the key --\n'
n0="$(nthreads)"
r0="$(idem_files)"
check "a keyed send: 200" "200" \
    "$(API_HOSTPORT="127.0.0.1:$pport" xr "$tok/ci-kickoff" --tool mail --stdin hi --header "Idempotency-Key=$K1" -- "${send_argv[@]}")"
first_out="$(rjson stdout)"
check "... one thread was made" "$((n0 + 1))" "$(nthreads)"
check "... one record was written" "$((r0 + 1))" "$(idem_files)"
check "... the records are 0600" "600" "$(stat -c %a "$idem_dir"/*.json | sort -u)"
lacks "... no record holds the key" "$(cat "$idem_dir"/*.json)" "$K1"
check "the same key and request again: 200" "200" \
    "$(API_HOSTPORT="127.0.0.1:$pport" xr "$tok/ci-kickoff" --tool mail --stdin hi --header "Idempotency-Key=$K1" -- "${send_argv[@]}")"
check "... the recorded stdout comes back" "$first_out" "$(rjson stdout)"
check "... and no second thread was made" "$((n0 + 1))" "$(nthreads)"
check "the same key, a different request: 422" "422" \
    "$(API_HOSTPORT="127.0.0.1:$pport" xr "$tok/ci-kickoff" --tool mail --stdin other --header "Idempotency-Key=$K1" -- "${send_argv[@]}")"
check "... and nothing was sent" "$((n0 + 1))" "$(nthreads)"
check "the same key from another token is a different key: 200" "200" \
    "$(API_HOSTPORT="127.0.0.1:$pport" xr "$tok/laptop" --tool mail --stdin hi --header "Idempotency-Key=$K1" -- send --from @ci-kickoff --to @reviewer --subject idem --body -)"
check "... and it ran" "$((n0 + 2))" "$(nthreads)"
check "a key that is too short: 400" "400" \
    "$(xr "$tok/ci-kickoff" --tool mail --stdin hi --header "Idempotency-Key=short" -- "${send_argv[@]}")"
check "a key with a bad character: 400" "400" \
    "$(xr "$tok/ci-kickoff" --tool mail --stdin hi --header "Idempotency-Key=bad key bad key bad key" -- "${send_argv[@]}")"
check "... neither sent anything" "$((n0 + 2))" "$(nthreads)"
check "a refused request (403) leaves no record" "403" \
    "$(xr "$tok/ci-kickoff" --tool mail --stdin hi --header "Idempotency-Key=refused-0123456789abcdef" -- send --from @operator --to @x --subject s --body -)"
check "... the record count is unchanged" "$((r0 + 2))" "$(idem_files)"
xr "$tok/laptop" --tool mail --header "Idempotency-Key=readonly-0123456789abcdef" -- list > /dev/null
check "a read-only verb ignores the key: no record" "$((r0 + 2))" "$(idem_files)"

printf -- '-- server: a restart keeps the records --\n'
stop_second
start_second
check "after a restart, the same key: 200" "200" \
    "$(API_HOSTPORT="127.0.0.1:$pport" xr "$tok/ci-kickoff" --tool mail --stdin hi --header "Idempotency-Key=$K1" -- "${send_argv[@]}")"
check "... the recorded stdout comes back" "$first_out" "$(rjson stdout)"
check "... and nothing ran" "$((n0 + 2))" "$(nthreads)"
contains "the log marks a replay" "$(cat "$work/second.log")" " ci-kickoff mail send 200 rc=0 replay"
lacks "the log never holds a key" "$(cat "$work/second.log")" "$K1"

printf -- '-- server: records expire --\n'
n1="$(nthreads)"
touch -d '71 hours ago' "$idem_dir"/*.json
check "a key 3 days old still replays" "200" \
    "$(API_HOSTPORT="127.0.0.1:$pport" xr "$tok/ci-kickoff" --tool mail --stdin hi --header "Idempotency-Key=$K1" -- "${send_argv[@]}")"
check "... and nothing ran" "$n1" "$(nthreads)"
touch -d '97 hours ago' "$idem_dir"/*.json
check "a key past 4 days runs again" "200" \
    "$(API_HOSTPORT="127.0.0.1:$pport" xr "$tok/ci-kickoff" --tool mail --stdin hi --header "Idempotency-Key=$K1" -- "${send_argv[@]}")"
check "... and made a thread" "$((n1 + 1))" "$(nthreads)"
touch -d '97 hours ago' "$idem_dir"/*.json
: > "$idem_dir/.tmp.leftover"; touch -d '97 hours ago' "$idem_dir/.tmp.leftover"
API_HOSTPORT="127.0.0.1:$pport" xr "$tok/ci-kickoff" --tool mail --stdin hi --header "Idempotency-Key=fresh-0123456789abcdef" -- "${send_argv[@]}" > /dev/null
check "writing a record prunes the old ones, and old temp files" "1" "$(find "$idem_dir" -type f | wc -l)"

printf -- '-- server: no record unless the verb completed, one run per key --\n'
cat > "$work/idem-unit.py" <<'PY'
import importlib.util, os, sys, threading, time

spec = importlib.util.spec_from_file_location("api", sys.argv[1])
api = importlib.util.module_from_spec(spec)
spec.loader.exec_module(api)
os.environ["FORK_SANDBOX_MAIL_ROOT"] = sys.argv[2]
d = api.idem_dir()
runs = []

def dies():
    runs.append("dies")
    raise api.ApiError(504, "killed")

try:
    api.run_idempotent("t", "half-0123456789abcdef", b"x", dies)
except api.ApiError:
    pass
print("half: records", len([n for n in os.listdir(d) if n.endswith(".json")]) if os.path.isdir(d) else 0)
print("half: claims left", len(api._inflight))

def ok():
    runs.append("ok")
    return 0, b"out", b""
print("half: retry", api.run_idempotent("t", "half-0123456789abcdef", b"x", dies if False else ok))

count = []
def slow():
    count.append(1)
    time.sleep(0.6)
    return 0, b"slow", b""
results = []
def go():
    results.append(api.run_idempotent("t", "conc-0123456789abcdef", b"y", slow))
threads = [threading.Thread(target=go) for _ in range(6)]
for t in threads: t.start()
for t in threads: t.join()
print("conc: runs", len(count), "replays", sum(1 for r in results if r[1]), "of", len(results))
api.IDEM_WAIT = 0.2
def slower():
    time.sleep(1)
    return 0, b"slower", b""
box = []
t = threading.Thread(target=lambda: box.append(api.run_idempotent("t", "wait-0123456789abcdef", b"z", slower)))
t.start(); time.sleep(0.2)
try:
    api.run_idempotent("t", "wait-0123456789abcdef", b"z", slower)
    print("wait: no 409")
except api.ApiError as e:
    print("wait:", e.status)
t.join()
PY
unit_out="$(python3 "$work/idem-unit.py" "$api" "$work/unit-root" 2>&1)"
contains "a verb killed before it completed leaves no record" "$unit_out" "half: records 0"
contains "... and no claim" "$unit_out" "half: claims left 0"
contains "... so the retry runs and gets its result" "$unit_out" "half: retry ((0, b'out', b''), False)"
contains "six concurrent requests with one key ran the verb once" "$unit_out" "conc: runs 1 replays 5 of 6"
contains "a request that waits too long for the holder gets 409" "$unit_out" "wait: 409"

check "two concurrent HTTP requests with one key make one thread" "1" "$(
    n="$(nthreads)"
    for i in 1 2 3; do
        ( API_HOSTPORT="127.0.0.1:$pport" RESP="$work/conc$i" xr "$tok/ci-kickoff" --tool mail --stdin hi \
            --header "Idempotency-Key=concurrent-0123456789abcdef" -- "${send_argv[@]}" > /dev/null ) &
    done
    wait
    echo $(( $(nthreads) - n )))"

printf -- '-- client: the retry budget --\n'
cat > "$work/proxy.py" <<'PY'
# A one-connection-at-a-time forwarder in front of the second server. argv:
# backend-port, plan. The plan is a comma list, one action per connection:
# pass, drop (forward the request, run it, discard the reply and close),
# status:N (answer N without forwarding). After the plan, every connection
# passes. Prints its own port, then serves until killed.
import socket, sys

backend, plan = int(sys.argv[1]), sys.argv[2].split(",")
srv = socket.socket()
srv.bind(("127.0.0.1", 0))
srv.listen(8)
print(srv.getsockname()[1], flush=True)

def read_request(c):
    buf = b""
    while b"\r\n\r\n" not in buf:
        chunk = c.recv(65536)
        if not chunk:
            return buf
        buf += chunk
    head, _, rest = buf.partition(b"\r\n\r\n")
    length = 0
    for line in head.split(b"\r\n"):
        if line.lower().startswith(b"content-length:"):
            length = int(line.split(b":")[1])
    while len(rest) < length:
        rest += c.recv(65536)
    return buf if len(rest) >= length else buf

def forward(req):
    b = socket.create_connection(("127.0.0.1", backend))
    b.sendall(req)
    out = b""
    while True:
        chunk = b.recv(65536)
        if not chunk:
            break
        out += chunk
    b.close()
    return out

while True:
    c, _ = srv.accept()
    action = plan.pop(0) if plan else "pass"
    req = read_request(c)
    if action.startswith("status:"):
        code = action.split(":")[1]
        body = b'{"error": "simulated"}\n'
        c.sendall(("HTTP/1.0 %s X\r\nContent-Type: application/json\r\nContent-Length: %d\r\n\r\n"
                   % (code, len(body))).encode() + body)
    else:
        reply = forward(req)
        if action == "pass":
            c.sendall(reply)
    c.close()
PY
start_proxy() {
    python3 "$work/proxy.py" "$pport" "$1" > "$work/proxy.port" 2>/dev/null &
    extra_pids+=("$!")
    local _
    for _ in $(seq 50); do [[ -s "$work/proxy.port" ]] && break; sleep 0.1; done
    proxy_port="$(cat "$work/proxy.port")"
    : > "$work/proxy.port"
}
# One shim call against $1 (host:port) with the budget in $2, as ci-kickoff.
shim_at() {
    local at="$1" budget="$2"; shift 2
    FORK_SANDBOX_MAIL_API_URL="http://$at" FORK_SANDBOX_MAIL_API_TOKEN_FILE="$tok/ci-kickoff" \
        FORK_SANDBOX_MAIL_API_RETRY_SECONDS="$budget" "$disp" "$@"
}
dead_port="$(free_port)"

shim_at "127.0.0.1:$dead_port" 0 mail --remote list > /dev/null 2> "$work/err"; rc=$?
check "budget 0: one attempt, exit 2" "2" "$rc"
check "budget 0: the one line is as before" "1" "$(wc -l < "$work/err")"
contains "budget 0: it is the cannot-reach line" "$(cat "$work/err")" "fork-sandbox mail --remote: cannot reach http://127.0.0.1:$dead_port"
lacks "budget 0: no retry line" "$(cat "$work/err")" "retrying"

start="$SECONDS"
shim_at "127.0.0.1:$dead_port" 3 mail --remote list > /dev/null 2> "$work/err"; rc=$?
check "a dead server and a 3 s budget: exit 2 after giving up" "2" "$rc"
contains "... a retry line names the attempt, the error and the wait" "$(cat "$work/err")" "attempt 1 failed (cannot reach http://127.0.0.1:$dead_port: "
contains "... and the wait" "$(cat "$work/err")" "retrying in "
contains "... the last error is printed" "$(tail -n 2 "$work/err" | head -n 1)" "cannot reach"
contains "... and the last line says how many attempts" "$(tail -n 1 "$work/err")" "gave up after "
check "... it waited out the budget" "1" "$(( SECONDS - start >= 3 ? 1 : 0 ))"
check "an invalid budget: exit 2" "2" "$(shim_at "127.0.0.1:$dead_port" soon mail --remote list > /dev/null 2> "$work/err"; echo $?)"
contains "... naming both keys" "$(cat "$work/err")" "FORK_SANDBOX_MAIL_API_RETRY_SECONDS or K8S_MAIL_API_RETRY_SECONDS"

mkdir -p "$work/retry-config"
printf 'K8S_MAIL_API_URL=http://127.0.0.1:%s\nK8S_MAIL_API_TOKEN_FILE=%s\nK8S_MAIL_API_RETRY_SECONDS=0\n' \
    "$dead_port" "$tok/ci-kickoff" > "$work/retry-config/k8s.env"
env -u FORK_SANDBOX_MAIL_API_URL -u FORK_SANDBOX_MAIL_API_TOKEN_FILE -u FORK_SANDBOX_MAIL_API_RETRY_SECONDS \
    FORK_SANDBOX_CONFIG_DIR="$work/retry-config" "$disp" mail --remote list > /dev/null 2> "$work/err"
check "the budget from k8s.env: 0 means one attempt" "1" "$(wc -l < "$work/err")"

printf -- '-- client: a mutating call rides out a stopped server --\n'
n0="$(nthreads)"
stop_second
(
    sleep 2
    "$api" serve --tokens "$tokens_file" --listen "127.0.0.1:$pport" 2>> "$work/second.log" &
    echo $! > "$work/second.pid"
    wait
) &
extra_pids+=("$!")
shim_at "127.0.0.1:$pport" 30 mail --remote send --from @ci-kickoff --to @reviewer \
    --subject outage --body - <<< "sent during an outage" > "$work/out" 2> "$work/err"; rc=$?
second_pid="$(cat "$work/second.pid")"; extra_pids+=("$second_pid")
check "send while the server is down for 2 s: exit 0 once it returns" "0" "$rc"
contains "... the retries were reported" "$(cat "$work/err")" "attempt 1 failed"
check "... the store holds exactly one new thread" "$((n0 + 1))" "$(nthreads)"
check "... and it is the one printed" "1" "$([[ -d "$FORK_SANDBOX_MAIL_ROOT/threads/$(cat "$work/out")" ]] && echo 1 || echo 0)"

printf -- '-- client: a lost response is not a second message --\n'
n0="$(nthreads)"
start_proxy "drop"
shim_at "127.0.0.1:$proxy_port" 30 mail --remote send --from @ci-kickoff --to @reviewer \
    --subject lost --body - <<< "the reply is lost" > "$work/out" 2> "$work/err"; rc=$?
check "the first reply is dropped, the retry succeeds: exit 0" "0" "$rc"
contains "... one retry was reported" "$(cat "$work/err")" "attempt 1 failed"
check "... the store holds exactly one new thread" "$((n0 + 1))" "$(nthreads)"
check "... the result is that thread's id" "1" "$([[ -d "$FORK_SANDBOX_MAIL_ROOT/threads/$(cat "$work/out")" ]] && echo 1 || echo 0)"
check "a reply (mail reply) the same way: one new message" "0" "$(
    tid_l="$(cat "$work/out")"
    before="$(find "$FORK_SANDBOX_MAIL_ROOT/threads/$tid_l" -type f -name '*.msg' 2>/dev/null | wc -l)"
    start_proxy "drop"
    shim_at "127.0.0.1:$proxy_port" 30 mail --remote reply --from @ci-kickoff --reply-to "$tid_l" --body - <<< "lost reply" > /dev/null 2>&1
    after="$(find "$FORK_SANDBOX_MAIL_ROOT/threads/$tid_l" -type f -name '*.msg' 2>/dev/null | wc -l)"
    echo $(( after - before - 1 )))"

printf -- '-- client: which failures are retried --\n'
start_proxy "status:503,status:502,status:504,status:409"
n0="$(nthreads)"
shim_at "127.0.0.1:$proxy_port" 60 mail --remote list > /dev/null 2> "$work/err"; rc=$?
check "503, 502, 504 and 409 are retried: exit 0" "0" "$rc"
check "... four retry lines" "4" "$(grep -c 'retrying in' "$work/err")"
contains "... the HTTP status is in the line" "$(cat "$work/err")" "HTTP 503: simulated"
start_proxy "status:404"
shim_at "127.0.0.1:$proxy_port" 60 mail --remote list > /dev/null 2> "$work/err"; rc=$?
check "a 404 is a real answer: exit 2 at once" "2" "$rc"
check "... one line, no retry" "1" "$(wc -l < "$work/err")"
start_proxy "status:400"
shim_at "127.0.0.1:$proxy_port" 60 mail --remote list > /dev/null 2> "$work/err"
check "a 400 is not retried" "1" "$(wc -l < "$work/err")"
start="$SECONDS"
shim_at "127.0.0.1:$pport" 60 mail --remote send --from @operator --to @x --subject s --body - <<< hi > /dev/null 2> "$work/err"; rc=$?
check "a real 403: exit 2" "2" "$rc"
check "... with one line, no retry, and quickly" "1" "$(( $(wc -l < "$work/err") == 1 && SECONDS - start < 3 ? 1 : 0 ))"

printf '== 15. the team entry ==\n'

# A digest beside the tokens file (or given to check) adds one operator
# entry labelled "team"; the file's own entries are untouched.
team_tok="$("$api" mint --role operator --label team | sed -n 1p)"
team_hash="$(printf '%s' "$team_tok" | sha256sum | cut -d' ' -f1)"
team_dir="$work/team-beside"; mkdir -p "$team_dir"
cp "$work/good.tokens" "$team_dir/tokens"
out="$("$api" check --tokens "$team_dir/tokens" 2>&1)"
check "no digest beside the file: the count is unchanged" "ok: 3 entries (1 operator, 2 client)" "$out"
printf '%s\n' "$team_hash" > "$team_dir/team-token-sha256"
out="$("$api" check --tokens "$team_dir/tokens" 2>&1)"
check "a digest beside the file adds one operator entry" "ok: 4 entries (2 operator, 2 client)" "$out"
out="$("$api" check --tokens "$work/good.tokens" --team-hash "$team_hash" 2>&1)"
check "check --team-hash does the same without a file" "ok: 4 entries (2 operator, 2 client)" "$out"

team_refuses() {
    local label="$1" want="$2" out rc; shift 2
    out="$("$@" 2>&1)"; rc=$?
    check "team: $label: exit 2" "2" "$rc"
    contains "team: $label: says why" "$out" "$want"
    check "team: $label: one line" "1" "$(printf '%s\n' "$out" | wc -l)"
    lacks "team: $label: no digest in the error" "$out" "$team_hash"
}
team_refuses "a malformed --team-hash" "team token hash" \
    "$api" check --tokens "$work/good.tokens" --team-hash nothex
team_refuses "an empty --team-hash" "team token hash" \
    "$api" check --tokens "$work/good.tokens" --team-hash ""
printf 'operator %s team - -\n' "$good_hash" > "$work/team-label.tokens"
team_refuses "a tokens-file entry labelled team" "duplicate label 'team'" \
    "$api" check --tokens "$work/team-label.tokens" --team-hash "$team_hash"
team_refuses "a digest that is already in the file" "share a token hash" \
    "$api" check --tokens "$work/good.tokens" --team-hash "$good_hash"
mkdir -p "$work/team-bad"; cp "$work/good.tokens" "$work/team-bad/tokens"
printf 'garbage\n' > "$work/team-bad/team-token-sha256"
team_refuses "a malformed team-token-sha256 file" "team token hash" \
    "$api" serve --tokens "$work/team-bad/tokens" --listen 127.0.0.1:0
: > "$work/team-bad/team-token-sha256"
team_refuses "an empty team-token-sha256 file" "team token hash" \
    "$api" serve --tokens "$work/team-bad/tokens" --listen 127.0.0.1:0

# Served: the team token is an operator, beside the entries that were there.
team_serve="$work/team-serve"; mkdir -p "$team_serve"
"$api" mint --role client --label teamreader --as @reader --caps read > "$work/teamreader.out"
sed -n 1p "$work/teamreader.out" > "$work/teamreader-token"
sed -n 2p "$work/teamreader.out" > "$team_serve/tokens"
printf '%s\n' "$team_hash" > "$team_serve/team-token-sha256"
team_port="$(free_port)"
"$api" serve --tokens "$team_serve/tokens" --listen "127.0.0.1:$team_port" 2>> "$work/team-server.log" &
team_pid=$!
extra_pids+=("$team_pid")
for _ in $(seq 100); do
    python3 -c 'import socket,sys; socket.create_connection(("127.0.0.1", int(sys.argv[1])), 1)' "$team_port" 2>/dev/null && break
    sleep 0.1
done
printf '%s' "$team_tok" > "$work/team-token"
team_xr() { API_HOSTPORT="127.0.0.1:$team_port" xr "$@"; }
check "the team token reads: 200" "200" "$(team_xr "$work/team-token" --tool mail -- list)"
check "... and the verb ran (rc 0)" "0" "$(rjson rc)"
check "the team token may post as @operator: 200" "200" \
    "$(team_xr "$work/team-token" --tool mail --stdin hi -- send --from @operator --to @x --subject team --body -)"
check "... and the verb ran (rc 0)" "0" "$(rjson rc)"
check "the team token may post as any name: 200" "200" \
    "$(team_xr "$work/team-token" --tool mail --stdin hi -- send --from @someone --to @x --subject team --body -)"
check "the team token may use the operator-only verbs: 200" "200" \
    "$(team_xr "$work/team-token" --tool postmaster -- status)"
check "the file's own client token still reads beside it: 200" "200" \
    "$(team_xr "$work/teamreader-token" --tool mail -- list)"
check "... and is still no operator: 403 posting as @operator" "403" \
    "$(team_xr "$work/teamreader-token" --tool mail --stdin hi -- send --from @operator --to @x --subject s --body -)"
printf 'wrong' > "$work/wrong-token"
check "a wrong token is still refused: 401" "401" "$(team_xr "$work/wrong-token" --tool mail -- list)"
printf '%s' "$team_hash" > "$work/team-hash-as-token"
check "the team digest is not itself a token: 401" "401" "$(team_xr "$work/team-hash-as-token" --tool mail -- list)"
sleep 0.2
lacks "the log never holds the team token" "$(cat "$work/team-server.log")" "$team_tok"
lacks "the log never holds the team digest" "$(cat "$work/team-server.log")" "$team_hash"
contains "the log labels the team token's calls" "$(cat "$work/team-server.log")" " team mail list 200 rc=0"
kill "$team_pid" 2>/dev/null; wait "$team_pid" 2>/dev/null

printf '== 14. context-upload ==\n'

cu_tid="$(as_ ci-kickoff mail --remote send --from @ci-kickoff --to @reviewer --subject "bundle" --body - <<< "b" 2>/dev/null)"
cu_ctx="$FORK_SANDBOX_MAIL_ROOT/.postmaster/context"
rm -rf "$work/cu-src"; mkdir -p "$work/cu-src/wheels"
head -c 31457280 /dev/urandom > "$work/cu-src/wheels/big.whl"
printf 'small\n' > "$work/cu-src/wheels/small.whl"
tar cf "$work/cu-30m.tar" -C "$work/cu-src" .
as_ ci-kickoff mail --remote context-upload "$cu_tid" --tar "$work/cu-30m.tar" > "$work/out" 2> "$work/err"
check "shim: a ~30 MiB context-upload exits 0" "0" "$?"
check "shim: the 30 MiB file is extracted intact" "$(sha256sum < "$work/cu-src/wheels/big.whl")" \
    "$(sha256sum < "$cu_ctx/$cu_tid/wheels/big.whl" 2>/dev/null)"
check "shim: the small file is extracted" "small" "$(cat "$cu_ctx/$cu_tid/wheels/small.whl" 2>/dev/null)"
check "shim: no upload spool is left behind" "" "$(find "$cu_ctx" -maxdepth 1 -name '.upload.*')"

cu_snapshot() { (cd "$cu_ctx" && find . ! -name '.lock' | LC_ALL=C sort && sha256sum "$cu_tid"/wheels/*); }
cu_before="$(cu_snapshot)"
mkdir -p "$work/cu-bad"; printf 'x\n' > "$work/cu-bad/f"; ln -sf /etc/passwd "$work/cu-bad/link"
tar cf "$work/cu-link.tar" -C "$work/cu-bad" .
python3 - "$work" <<'PY'
import io, sys, tarfile
w = sys.argv[1]
for name, member in (("abs", "/tmp/cu-abs"), ("dotdot", "./sub/../../cu-up")):
    with tarfile.open("%s/cu-%s.tar" % (w, name), "w", format=tarfile.GNU_FORMAT) as t:
        ti = tarfile.TarInfo(member); data = b"x\n"; ti.size = len(data)
        t.addfile(ti, io.BytesIO(data))
PY
for cu_bad in link abs dotdot; do
    as_ ci-kickoff mail --remote context-upload "$cu_tid" --tar "$work/cu-$cu_bad.tar" > /dev/null 2> "$work/err"
    check "shim: a tar with a $cu_bad entry exits 1, as locally" "1" "$?"
    check "shim: the refused $cu_bad tar changes nothing on disk" "$cu_before" "$(cu_snapshot)"
done
contains "shim: the refusal is the extract guard's" "$(cat "$work/err")" "context-upload: contains a '..' path component"

as_ reader mail --remote context-upload "$cu_tid" --tar "$work/cu-link.tar" > /dev/null 2> "$work/err"
check "shim: a token without cap grant: exit 2" "2" "$?"
contains "shim: and names the cap" "$(cat "$work/err")" "HTTP 403: this token lacks the 'grant' cap"
as_ ci-kickoff mail --remote context-upload 0123456789abcdef --tar "$work/cu-link.tar" > /dev/null 2> "$work/err"
check "shim: an unknown thread: exit 2" "2" "$?"
contains "shim: an unknown thread: 404" "$(cat "$work/err")" "HTTP 404: no such thread"
as_ ci-kickoff mail --remote context-upload "$cu_tid" --tar "$work/no-such.tar" > /dev/null 2> "$work/err"
check "shim: a missing tar file: exit 1, as locally" "1" "$?"
contains "shim: a missing tar file: the local message" "$(cat "$work/err")" "--tar file '$work/no-such.tar' not found"

check "upload: no token: 401" "401" "$(xr - --path "/v1/context-upload/$cu_tid" --raw x)"
check "upload: a malformed thread id: 400" "400" "$(xr "$tok/ci-kickoff" --path "/v1/context-upload/..%2fx" --raw x)"
check "upload: no Content-Length: 411" "411" "$(xr "$tok/ci-kickoff" --path "/v1/context-upload/$cu_tid" --no-length --raw x)"
check "upload: a claim over 256 MiB: 413 without the body" "413" \
    "$(xr "$tok/ci-kickoff" --path "/v1/context-upload/$cu_tid" --claim-length 268435457 --raw x)"
contains "upload: the 413 names the cap's key" "$(rjson error)" "FORK_SANDBOX_CONTEXT_UPLOAD_MAX_BYTES"
check "upload: GET is 405" "405" "$(xr "$tok/ci-kickoff" --method GET --path "/v1/context-upload/$cu_tid" --raw x)"
check "exec: context-upload --tar is refused: 403" "403" \
    "$(xr "$tok/ci-kickoff" --tool mail -- context-upload "$cu_tid" --tar /etc/passwd)"
contains "exec: the refusal points at the upload endpoint" "$(rjson error)" "/v1/context-upload/"
check "exec: context-upload --clear needs cap grant: 403" "403" \
    "$(xr "$tok/reader" --tool mail -- context-upload "$cu_tid" --clear)"
check "--context-ro on grant is still refused: 403" "403" \
    "$(xr "$tok/laptop" --tool mail -- grant "$cu_tid" --context-ro /tmp)"
contains "--context-ro on grant: says why" "$(rjson error)" "a host path has no meaning over the API"
check "--context-ro on send is still refused: 403" "403" \
    "$(xr "$tok/laptop" --tool mail --stdin hi -- send --from @operator --to @x --subject s --body - --context-ro /tmp)"

# A server whose caps are small: an over-cap upload is answered before the
# body is read and the client stops sending; the total cap is the verb's.
cport="$(free_port)"
FORK_SANDBOX_CONTEXT_UPLOAD_MAX_BYTES=1048576 FORK_SANDBOX_CONTEXT_TOTAL_MAX_BYTES=32000000 \
    "$api" serve --tokens "$tokens_file" --listen "127.0.0.1:$cport" 2>> "$work/capped.log" &
extra_pids+=("$!")
for _ in $(seq 100); do
    python3 -c 'import socket,sys; socket.create_connection(("127.0.0.1", int(sys.argv[1])), 1)' "$cport" 2>/dev/null && break
    sleep 0.1
done
shim_capped() {
    FORK_SANDBOX_MAIL_API_URL="http://127.0.0.1:$cport" FORK_SANDBOX_MAIL_API_RETRY_SECONDS=0 \
        FORK_SANDBOX_MAIL_API_TOKEN_FILE="$tok/ci-kickoff" "$disp" "$@"
}
shim_capped mail --remote context-upload "$cu_tid" --tar "$work/cu-30m.tar" > /dev/null 2> "$work/err"
check "capped: an upload over the per-upload cap: exit 2" "2" "$?"
contains "capped: the client reads the 413, not a reset" "$(cat "$work/err")" \
    "HTTP 413: the tar is 31467520 bytes, over the per-upload cap of 1048576 bytes (FORK_SANDBOX_CONTEXT_UPLOAD_MAX_BYTES)"
check "capped: the over-cap upload changes nothing on disk" "$cu_before" "$(cu_snapshot)"
cu2_tid="$(as_ ci-kickoff mail --remote send --from @ci-kickoff --to @reviewer --subject "bundle two" --body - <<< "b" 2>/dev/null)"
rm -rf "$work/cu-src2"; mkdir -p "$work/cu-src2"; head -c 600000 /dev/urandom > "$work/cu-src2/w.whl"
tar cf "$work/cu-small.tar" -C "$work/cu-src2" .
shim_capped mail --remote context-upload "$cu2_tid" --tar "$work/cu-small.tar" > /dev/null 2> "$work/err"
check "capped: an upload over the total cap exits 1, as locally" "1" "$?"
contains "capped: the total refusal names its key" "$(cat "$work/err")" "FORK_SANDBOX_CONTEXT_TOTAL_MAX_BYTES"
check "capped: the over-total upload writes no bundle" "0" "$([[ -e "$cu_ctx/$cu2_tid" ]] && echo 1 || echo 0)"

as_ ci-kickoff mail --remote context-upload "$cu_tid" --clear > /dev/null 2> "$work/err"
check "shim: context-upload --clear exits 0" "0" "$?"
check "shim: --clear removes the bundle" "0" "$([[ -e "$cu_ctx/$cu_tid" ]] && echo 1 || echo 0)"
shim_capped mail --remote context-upload "$cu2_tid" --tar "$work/cu-small.tar" > /dev/null 2> "$work/err"
check "capped: after --clear the freed bytes take the upload" "0" "$?"
contains "the log has the upload's line" "$(cat "$server_log")" " ci-kickoff mail context-upload 200 rc=0"

printf '== 13. the log ==\n'

sleep 0.2
log_text="$(cat "$server_log")"
leaked=0
for t in "$tok/laptop" "$tok/ci-kickoff" "$tok/bot" "$tok/reader"; do
    grep -qF -- "$(cat "$t")" "$server_log" && leaked=1
done
check "the log holds no token" "0" "$leaked"
lacks "the log holds no body string" "$log_text" "/etc/passwd"
lacks "the log holds no shim body string" "$log_text" "BODY-SENTINEL-4471"
lacks "the log holds no attachment name" "$log_text" "patch.diff"
lacks "the log holds no attachment content" "$log_text" "PATCH-SENTINEL"
lacks "the log holds no argv value" "$log_text" "stuck on CI"
contains "the log has a line with the label, tool, verb and status" "$log_text" " ci-kickoff mail send 200 rc=0"
contains "the log has the operator's flag call" "$log_text" " laptop postmaster flag 200 rc=0"
contains "the log shows a refusal" "$log_text" " ci-kickoff postmaster flag 403 rc=-"
contains "the log shows an unauthenticated request" "$log_text" " - - - 401 rc=-"
lacks "the log never holds a hash" "$log_text" "$good_hash"

printf '\n%s passed, %s failed\n' "$pass" "$fail"
(( fail == 0 )) || exit 1
