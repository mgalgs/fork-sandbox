#!/usr/bin/env bash
# fork-sandbox-agy-proxy-test.sh — the per-run Gemini key proxy, on its own
#
# Usage: tests/fork-sandbox-agy-proxy-test.sh
#
# Runs scripts/fork-sandbox-agy-proxy.py against a STUB upstream: an https
# server on loopback with a throwaway self-signed certificate, trusted
# through SSL_CERT_FILE, so TLS verification stays on. Never the network.
#
# What it pins:
#   - a client-supplied key (header, query parameter, Authorization) never
#     reaches upstream; upstream sees ONLY the real key;
#   - a path or method outside the allowlist is answered 403 and never
#     reaches upstream;
#   - a streamed response reaches the client chunk by chunk, not buffered;
#   - the model list `agy models` fetches is forwarded;
#   - oversized headers and bodies are refused;
#   - the log names method, path without query, and status, and never a key;
#   - an http:// upstream, a loose agy.env and a missing key are refused;
#   - the proxy removes its socket and exits on TERM and when the process it
#     watches is gone;
#   - guard stops a command whose proxy went away, and passes a live one's
#     exit code through.

set -uo pipefail

repo_dir="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
proxy="$repo_dir/scripts/fork-sandbox-agy-proxy.py"
pass=0; fail=0; tmpdirs=(); pids=()
cleanup() {
    local p d
    for p in "${pids[@]-}"; do [[ -n "$p" ]] && kill "$p" 2>/dev/null; done
    for d in "${tmpdirs[@]-}"; do [[ -n "$d" && -d "$d" ]] && rm -rf -- "$d"; done
}
trap cleanup EXIT
ok() { printf '  ok    %s\n' "$1"; pass=$(( pass + 1 )); }
no() { printf '  FAIL  %s\n' "$1"; [[ -n "${2:-}" ]] && printf '        %s\n' "$2"; fail=$(( fail + 1 )); }
check() { if [[ "$2" == "$3" ]]; then ok "$1"; else no "$1" "expected '$2', got '$3'"; fi; }
contains() { case "$3" in *"$2"*) ok "$1" ;; *) no "$1" "expected '$2' in: $3" ;; esac; }
lacks() { case "$3" in *"$2"*) no "$1" "did not expect '$2' in: $3" ;; *) ok "$1" ;; esac; }

mkdir -p /var/tmp/claude-scratch
t="$(mktemp -d /var/tmp/claude-scratch/agy-proxy-test.XXXXXX)"; tmpdirs+=("$t")
tools="$(mktemp -d)"; tmpdirs+=("$tools")
REAL=real-key-PROXY-SENTINEL-5150
CLIENT=client-key-must-not-pass
QKEY=query-key-must-not-pass

# A throwaway CA-less self-signed certificate for "localhost".
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=localhost \
    -addext 'subjectAltName=DNS:localhost' \
    -keyout "$t/tls.key" -out "$t/tls.crt" >/dev/null 2>&1 \
    || { echo "openssl could not make a test certificate" >&2; exit 1; }

# The stub upstream: records every request it gets as one JSON line, then
# answers. :streamGenerateContent sends three chunks 0.6s apart.
cat > "$tools/upstream.py" <<'PY'
import http.server, json, ssl, sys, time
log, portfile, cert, key = sys.argv[1:5]
class H(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def record(self, body):
        with open(log, "a") as fh:
            fh.write(json.dumps({"method": self.command, "path": self.path,
                                 "headers": {k.lower(): v for k, v in self.headers.items()},
                                 "body": body.decode(errors="replace")}) + "\n")
    def do_GET(self):
        self.record(b"")
        body = b'{"models":[{"name":"models/gemini-4-neon"}]}'
        self.send_response(200); self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body))); self.end_headers()
        self.wfile.write(body)
    def do_POST(self):
        n = int(self.headers.get("Content-Length", "0"))
        self.record(self.rfile.read(n))
        if ":streamGenerateContent" in self.path:
            self.send_response(200); self.send_header("Content-Type", "text/event-stream")
            self.send_header("Transfer-Encoding", "chunked"); self.end_headers()
            for i in range(3):
                d = b"data: {\"chunk\": %d}\r\n\r\n" % i
                self.wfile.write(b"%x\r\n%s\r\n" % (len(d), d)); self.wfile.flush()
                time.sleep(0.6)
            self.wfile.write(b"0\r\n\r\n"); self.wfile.flush()
        else:
            body = b'{"ok":true}'
            self.send_response(200); self.send_header("Content-Length", str(len(body)))
            self.end_headers(); self.wfile.write(body)
srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER); ctx.load_cert_chain(cert, key)
srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
open(portfile, "w").write(str(srv.server_address[1]))
srv.serve_forever()
PY

# The client: one raw HTTP/1.1 request over the unix socket. Prints the
# status line, then for each body read the seconds since the request went
# out, and finally the whole raw response on a line of its own.
cat > "$tools/client.py" <<'PY'
import socket, sys, time, json
sock, method, path = sys.argv[1:4]
headers = json.loads(sys.argv[4]) if len(sys.argv) > 4 else {}
body = sys.argv[5].encode() if len(sys.argv) > 5 else b""
s = socket.socket(socket.AF_UNIX); s.connect(sock)
req = f"{method} {path} HTTP/1.1\r\nHost: 127.0.0.1\r\n"
for k, v in headers.items(): req += f"{k}: {v}\r\n"
if body or method == "POST": req += f"Content-Length: {len(body)}\r\n"
s.sendall(req.encode() + b"\r\n" + body)
t0 = time.time(); raw = b""; times = []
while True:
    d = s.recv(65536)
    if not d: break
    raw += d
    if b"chunk" in d: times.append(round(time.time() - t0, 2))
print(raw.split(b"\r\n", 1)[0].decode())
print("times", " ".join(map(str, times)))
print("raw", json.dumps(raw.decode(errors="replace")))
PY

upstream_log="$t/upstream.jsonl"; : > "$upstream_log"
python3 -I "$tools/upstream.py" "$upstream_log" "$t/port" "$t/tls.crt" "$t/tls.key" &
pids+=("$!")
for _ in {1..100}; do [[ -s "$t/port" ]] && break; sleep .05; done
port="$(cat "$t/port")"

env_file="$t/agy.env"
install -m 600 /dev/null "$env_file"
printf 'GEMINI_API_KEY=%s\nGOOGLE_GEMINI_BASE_URL=https://localhost:%s\n' "$REAL" "$port" > "$env_file"

sockdir="$t/bridge"; mkdir -m 700 "$sockdir"
sock="$sockdir/proxy.sock"
plog="$t/proxy.log"

# start_proxy [extra args...]: start serve, wait for its socket; sets ppid.
start_proxy() {
    SSL_CERT_FILE="$t/tls.crt" python3 -I "$proxy" serve --env-file "$env_file" \
        --socket "$sock" --log "$plog" "$@" 2>>"$t/proxy.err" &
    ppid=$!; pids+=("$ppid"); disown "$ppid"
    for _ in {1..100}; do [[ -S "$sock" ]] && break; sleep .05; done
}
start_proxy
req() { python3 -I "$tools/client.py" "$sock" "$@"; }
upstream_count() { wc -l < "$upstream_log" | tr -d ' '; }

printf '== startup ==\n'
if [[ -S "$sock" ]]; then ok "the proxy listens on its unix socket"; else no "the proxy listens on its unix socket" "$(cat "$t/proxy.err")"; fi
check "the socket has no group or other access" 00 "$(stat -c %a "$sock" | cut -c2-3)"
lacks "the key is not on the proxy's command line" "$REAL" "$(tr '\0' ' ' < "/proc/$ppid/cmdline")"

printf '== a client key never reaches upstream ==\n'
out="$(req POST "/v1beta/models/gemini-4-neon:generateContent?key=$QKEY&alt=json" \
    "{\"x-goog-api-key\": \"$CLIENT\", \"Authorization\": \"Bearer $CLIENT\", \"X-Goog-User-Project\": \"p\", \"Cookie\": \"c=$CLIENT\"}" '{"contents":[]}')"
contains "generateContent is forwarded" "HTTP/1.1 200" "$out"
last="$(tail -1 "$upstream_log")"
check "upstream got the real key, and only it" "$REAL" "$(jq -r '.headers["x-goog-api-key"]' <<<"$last")"
check "no Authorization header reached upstream" null "$(jq -r '.headers.authorization' <<<"$last")"
check "no cookie or billing-project header reached upstream" 'null null' \
    "$(jq -r '"\(.headers.cookie) \(.headers["x-goog-user-project"])"' <<<"$last")"
check "the key query parameter was dropped, others kept" \
    "/v1beta/models/gemini-4-neon:generateContent?alt=json" "$(jq -r .path <<<"$last")"
check "the body went through" '{"contents":[]}' "$(jq -r .body <<<"$last")"
check "the Host header names the upstream" "localhost:$port" "$(jq -r .headers.host <<<"$last")"
lacks "no client key anywhere in what upstream saw" "$CLIENT" "$(cat "$upstream_log")"
lacks "no query key anywhere in what upstream saw" "$QKEY" "$(cat "$upstream_log")"

printf '== the model list ==\n'
out="$(req GET "/v1beta/models?pageSize=50&key=$QKEY")"
contains "GET /v1beta/models is forwarded" "HTTP/1.1 200" "$out"
contains "the list comes back" "gemini-4-neon" "$out"
check "the list query keeps pageSize, loses key" "/v1beta/models?pageSize=50" \
    "$(tail -1 "$upstream_log" | jq -r .path)"
out="$(req GET "/v1beta/models/gemini-4-neon")"
contains "one model's lookup is forwarded" "HTTP/1.1 200" "$out"

printf '== streaming is not buffered ==\n'
out="$(req POST "/v1beta/models/gemini-4-neon:streamGenerateContent?alt=sse" '{}' '{"contents":[]}')"
contains "the stream answers 200" "HTTP/1.1 200" "$out"
times="$(sed -n 's/^times //p' <<<"$out")"
read -r -a ts <<<"$times"
if (( ${#ts[@]} >= 2 )) && awk -v a="${ts[0]}" -v b="${ts[-1]}" 'BEGIN { exit !(a < 0.5 && b - a >= 0.9) }'; then
    ok "chunks arrive as upstream sends them (first at ${ts[0]}s, last at ${ts[-1]}s)"
else
    no "chunks arrive as upstream sends them" "arrival times: $times"
fi
raw="$(sed -n 's/^raw //p' <<<"$out" | jq -r .)"
for i in 0 1 2; do contains "chunk $i arrives" "{\"chunk\": $i}" "$raw"; done

printf '== only the allowlist is forwarded ==\n'
before="$(upstream_count)"
for probe in "GET /v1/models" "GET /v1beta/files" "POST /v1beta/models" \
    "POST /v1beta/models/gemini-4-neon:batchGenerateContent" \
    "GET /v1beta/models/../../etc/passwd" "GET /v1beta/models/a/b" \
    "POST /v1beta/cachedContents" "GET /" "DELETE /v1beta/models/gemini-4-neon" \
    "PUT /v1beta/models/gemini-4-neon:generateContent"; do
    # shellcheck disable=SC2086  # method and path are two words
    out="$(req $probe)"
    contains "$probe is refused 403" "HTTP/1.1 403" "$out"
done
check "no refused request reached upstream" "$before" "$(upstream_count)"

printf '== bounds ==\n'
many='{'; for i in $(seq 1 70); do many+="\"X-H$i\": \"v\","; done; many+='"X-Last": "v"}'
out="$(req GET /v1beta/models "$many")"
contains "too many headers are refused" "HTTP/1.1 431" "$out"
out="$(python3 -I - "$sock" <<'PY'
import socket, sys
s = socket.socket(socket.AF_UNIX); s.connect(sys.argv[1])
s.sendall(b"POST /v1beta/models/m:generateContent HTTP/1.1\r\nHost: x\r\nContent-Length: 999999999\r\n\r\n")
print(s.recv(200).split(b"\r\n")[0].decode())
PY
)"
contains "an oversized body is refused" "413" "$out"
check "neither reached upstream" "$before" "$(upstream_count)"

printf '== the log ==\n'
logtext="$(cat "$plog")"
contains "the log names method, path and status" "POST /v1beta/models/gemini-4-neon:streamGenerateContent 200" "$logtext"
contains "a refusal is logged" "GET /v1/models 403" "$logtext"
lacks "the log has no query string" "alt=" "$logtext"
lacks "the log never holds the real key" "$REAL" "$logtext"
lacks "the log never holds a client key" "$CLIENT" "$logtext"
lacks "the log never holds a query key" "$QKEY" "$logtext"

printf '== lifecycle ==\n'
kill -TERM "$ppid"
for _ in {1..50}; do kill -0 "$ppid" 2>/dev/null || break; sleep .1; done
if kill -0 "$ppid" 2>/dev/null; then no "TERM stops the proxy"; else ok "TERM stops the proxy"; fi
if [[ -e "$sock" ]]; then no "TERM removes the socket"; else ok "TERM removes the socket"; fi

sleep 300 & watched=$!; pids+=("$watched")
start_proxy --watch-pid "$watched"
kill "$watched"
for _ in {1..50}; do kill -0 "$ppid" 2>/dev/null || break; sleep .1; done
if kill -0 "$ppid" 2>/dev/null; then no "the proxy exits when the runner it watches is gone"; else ok "the proxy exits when the runner it watches is gone"; fi
if [[ -e "$sock" ]]; then no "...and removes its socket"; else ok "...and removes its socket"; fi

printf '== guard ==\n'
start_proxy
python3 -I "$proxy" guard --socket "$sock" --dead-marker "$t/dead" -- bash -c 'exit 7' 2>/dev/null
check "guard passes a command's exit code through" 7 "$?"
check "a live proxy leaves no dead marker" no "$([[ -e "$t/dead" ]] && echo yes || echo no)"
( sleep 1; kill -KILL "$ppid" ) &
start="$(date +%s)"
gout="$(python3 -I "$proxy" guard --socket "$sock" --dead-marker "$t/dead" -- \
    bash -c 'sleep 60; echo finished' 2>&1)"
grc=$?
took=$(( $(date +%s) - start ))
check "a leg whose proxy died fails" 1 "$grc"
if (( took < 30 )); then ok "...promptly, not at its own timeout (${took}s)"; else no "...promptly" "${took}s"; fi
lacks "...and the command was stopped" finished "$gout"
contains "...saying why" "is not answering" "$gout"
check "...and the dead marker is set" yes "$([[ -e "$t/dead" ]] && echo yes || echo no)"
rm -f "$t/dead"
python3 -I "$proxy" guard --socket "$sock" --dead-marker "$t/dead" -- touch "$t/ran" 2>/dev/null
check "a dead proxy at the start stops the leg before it runs" "1 no" \
    "$? $([[ -e "$t/ran" ]] && echo yes || echo no)"

printf '== refusals ==\n'
bad="$t/bad.env"; install -m 600 /dev/null "$bad"
printf 'GEMINI_API_KEY=k\nGOOGLE_GEMINI_BASE_URL=http://localhost:%s\n' "$port" > "$bad"
out="$(python3 -I "$proxy" serve --env-file "$bad" --socket "$t/x.sock" --log "$t/x.log" 2>&1)"
contains "an http:// upstream is refused" "must be an https://" "$out"
printf 'GEMINI_API_KEY=\n' > "$bad"
out="$(python3 -I "$proxy" serve --env-file "$bad" --socket "$t/x.sock" --log "$t/x.log" 2>&1)"
contains "a missing key is refused" "no usable GEMINI_API_KEY" "$out"
printf 'GEMINI_API_KEY=k\n' > "$bad"; chmod 644 "$bad"
out="$(python3 -I "$proxy" serve --env-file "$bad" --socket "$t/x.sock" --log "$t/x.log" 2>&1)"
contains "a group- or world-readable agy.env is refused" "0600 or stricter" "$out"
if [[ -e "$t/x.sock" ]]; then no "a refused start leaves no socket"; else ok "a refused start leaves no socket"; fi

printf '\n%d ok / %d fail\n' "$pass" "$fail"
(( fail == 0 ))
