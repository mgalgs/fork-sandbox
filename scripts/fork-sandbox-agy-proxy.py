#!/usr/bin/env python3
"""fork-sandbox-agy-proxy.py -- keep the Gemini API key out of agy sandboxes

Usage:
  fork-sandbox-agy-proxy.py serve --env-file FILE --socket PATH --log FILE
                                  [--watch-pid PID]
  fork-sandbox-agy-proxy.py guard --socket PATH --dead-marker FILE
                                  -- COMMAND [ARG...]
  fork-sandbox-agy-proxy.py --help

An agy leg needs a Gemini API key, and that key is long-lived and billable.
Rather than put it in the sandbox, fork-sandbox.sh runs ONE of these per run,
on the host, and the sandbox gets a fixed, non-secret placeholder key and a
base URL that reaches this proxy through the backend's --bridge. The proxy
throws away whatever credential the client sent and adds the real key on the
way out. The real key never exists inside the sandbox: not in its
environment, its files, or any process's argv.

serve
  Reads GEMINI_API_KEY, and optionally GOOGLE_GEMINI_BASE_URL, from
  --env-file itself -- the operator's agy.env, which must be a regular file
  owned by this user and mode 0600 or stricter. The key is never taken on a
  command line (argv is world-readable through /proc) and never written
  anywhere. GOOGLE_GEMINI_BASE_URL, when set, is the proxy's UPSTREAM and
  must be https; the default is https://generativelanguage.googleapis.com.
  TLS is verified against the system trust store (SSL_CERT_FILE overrides
  it, as for any OpenSSL client).

  Listens on a unix socket, --socket, never on a TCP port. The caller puts it
  in a directory of its own, mode 0700, holding nothing else: the backend
  binds that whole directory into the sandbox (read-only).

  Forwards only what agy calls (FORWARDED below): generation, streamed
  generation, token counting, and the model list and model lookup `agy
  models` makes, all under /v1beta. Anything else is answered 403 without
  contacting upstream. On every forwarded request it removes any credential
  the client sent -- the x-goog-api-key and Authorization headers, the
  key/access_token/oauth_token query parameters, cookies and IAM headers --
  and sets x-goog-api-key to the real key. Responses stream back chunk by
  chunk as they arrive, never buffered: a buffered streamGenerateContent
  breaks agy's progress and its timeout. Redirects are passed back, never
  followed. Requests are bounded: at most MAX_HEADERS headers of at most
  MAX_HEADER_BYTES in total, a body of at most MAX_BODY bytes, and at most
  MAX_CLIENTS connections at once.

  Logs one line per request to --log: UTC time, method, path WITHOUT its
  query string, status. Never a header value, a body or the key.

  Exits, removing its socket, on TERM, HUP or INT, and on its own when
  --watch-pid (the runner) is gone, so a runner killed outright does not
  leave a key-holding process behind. It starts its own session, so a
  signal meant for the runner's process group does not end it early: the
  runner stops it explicitly, last.

guard
  Runs COMMAND -- one agy leg's whole sandbox invocation -- and stops it if
  the proxy goes away mid-leg, so a leg whose key proxy died fails at once
  instead of retrying into a dead socket until its timeout. Before starting,
  and every couple of seconds after, it connects to --socket; when that fails
  twice running it says so on stderr, creates --dead-marker (the runner reads
  it to give the leg a clear harness_error), and sends TERM, then KILL, to
  COMMAND and every process under it. COMMAND stays in the caller's process
  group, so a signal to that group (`fork-sandbox stop`) still reaches the
  leg directly; TERM, HUP and INT sent to the guard alone are passed on to
  COMMAND. The exit code is COMMAND's own, or 1 when the guard stopped it.
"""

import argparse
import http.client
import http.server
import os
import re
import signal
import socket
import socketserver
import ssl
import stat
import subprocess
import sys
import threading
import time
import urllib.parse

DEFAULT_UPSTREAM = "https://generativelanguage.googleapis.com"

# What agy calls with GOOGLE_GEMINI_BASE_URL set: POST
# /v1beta/models/<slug>:streamGenerateContent for a turn (and its non-streamed
# and token-counting siblings), and GET /v1beta/models[/<slug>] for `agy
# models`. A model id is one path segment of plain characters, so nothing
# here can climb out of /v1beta/models.
_MODEL = r"[A-Za-z0-9][A-Za-z0-9._-]{0,127}"
FORWARDED = (
    ("POST", re.compile(
        rf"/v1beta/models/{_MODEL}:(generateContent|streamGenerateContent|countTokens)")),
    ("GET", re.compile(r"/v1beta/models")),
    ("GET", re.compile(rf"/v1beta/models/{_MODEL}")),
)

MAX_HEADERS = 64
MAX_HEADER_BYTES = 64 * 1024
MAX_BODY = 64 * 1024 * 1024
MAX_PATH = 2048
MAX_CLIENTS = 32
CLIENT_TIMEOUT = 120
UPSTREAM_TIMEOUT = 600
CHUNK = 64 * 1024

# Never forwarded, in either direction: hop-by-hop headers this proxy
# re-frames itself.
HOP_BY_HOP = {
    "connection", "keep-alive", "proxy-connection", "te", "trailer",
    "transfer-encoding", "upgrade", "content-length", "host",
}
# Credentials a client might send. Removed from every request, whatever
# their value; the real key is added after.
CREDENTIAL_HEADERS = {
    "x-goog-api-key", "authorization", "proxy-authorization", "cookie",
    "x-goog-user-project",
}
CREDENTIAL_PARAMS = {"key", "access_token", "oauth_token"}


def fail(msg):
    print(f"fork-sandbox-agy-proxy: {msg}", file=sys.stderr)
    sys.exit(1)


def read_env_file(path):
    """GEMINI_API_KEY and GOOGLE_GEMINI_BASE_URL from agy.env, checked."""
    try:
        st = os.lstat(path)
    except OSError as e:
        fail(f"cannot read {path}: {e.strerror}")
    if not stat.S_ISREG(st.st_mode):
        fail(f"{path} is not a regular file")
    if st.st_uid != os.getuid():
        fail(f"{path} is not owned by you")
    if st.st_mode & 0o077:
        fail(f"{path} is mode {st.st_mode & 0o777:o}; it holds a secret, so "
             f"it must be 0600 or stricter")
    values = {}
    with open(path, encoding="utf-8", errors="strict") as fh:
        for line in fh:
            line = line.rstrip("\n")
            if not line.strip() or line.lstrip().startswith("#"):
                continue
            name, sep, value = line.partition("=")
            if not sep:
                fail(f"{path} has a line that is not NAME=VALUE")
            if len(value) >= 2 and value[0] == value[-1] and value[0] in "'\"":
                value = value[1:-1]
            values[name] = value
    key = values.get("GEMINI_API_KEY", "")
    # A header value: printable ASCII, no spaces, so it cannot split a header.
    if not re.fullmatch(r"[\x21-\x7e]+", key):
        fail(f"{path} has no usable GEMINI_API_KEY")
    return key, values.get("GOOGLE_GEMINI_BASE_URL", "") or DEFAULT_UPSTREAM


def parse_upstream(url):
    u = urllib.parse.urlsplit(url)
    if u.scheme != "https" or not u.hostname:
        fail("GOOGLE_GEMINI_BASE_URL must be an https:// URL (it is the "
             "proxy's upstream)")
    if u.username or u.password or u.query or u.fragment:
        fail("GOOGLE_GEMINI_BASE_URL may not carry credentials, a query or "
             "a fragment")
    try:
        port = u.port or 443
    except ValueError:
        fail("GOOGLE_GEMINI_BASE_URL has an invalid port")
    return u.hostname, port, u.path.rstrip("/")


def clean_for_log(text):
    return re.sub(r"[^\x21-\x7e]", "?", text)[:300]


class Logger:
    def __init__(self, path):
        fd = os.open(path, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
        self.fh = os.fdopen(fd, "a", buffering=1)
        self.lock = threading.Lock()

    def line(self, text):
        stamp = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
        with self.lock:
            self.fh.write(f"{stamp} {text}\n")


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    timeout = CLIENT_TIMEOUT
    server_version = "fork-sandbox-agy-proxy"
    sys_version = ""

    # BaseHTTPRequestHandler logs to stderr with the client address; a unix
    # client has none. Every response goes through log_request instead.
    def log_message(self, format, *args):  # noqa: A002 -- the base's name
        pass

    def address_string(self):
        return "sandbox"

    def log_request(self, code="-", size="-"):
        method = getattr(self, "command", None) or "-"
        path = (getattr(self, "path", None) or "-").split("?", 1)[0]
        status = code.value if hasattr(code, "value") else code
        self.server.logger.line(
            f"{clean_for_log(method)} {clean_for_log(path)} {status}")

    def handle(self):
        if not self.server.slots.acquire(blocking=False):
            self.close_connection = True
            try:
                self.wfile.write(b"HTTP/1.1 503 Service Unavailable\r\n"
                                 b"Content-Length: 0\r\nConnection: close\r\n\r\n")
            except OSError:
                pass
            self.server.logger.line("- - 503 (too many connections)")
            return
        try:
            super().handle()
        finally:
            self.server.slots.release()

    def deny(self, code, why):
        body = (why + "\n").encode()
        self.send_response(code)
        self.send_header("Content-Type", "text/plain")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(body)
        self.close_connection = True

    def do_GET(self):
        self.forward()

    def do_POST(self):
        self.forward()

    def do_PUT(self):
        self.deny(403, "not forwarded")

    do_DELETE = do_PATCH = do_HEAD = do_OPTIONS = do_CONNECT = do_TRACE = do_PUT

    def read_body(self):
        """The request body, bounded; None after an error response."""
        te = self.headers.get("Transfer-Encoding", "").strip().lower()
        if te and te != "chunked":
            self.deny(501, "unsupported transfer encoding")
            return None
        if te == "chunked":
            parts, total = [], 0
            while True:
                line = self.rfile.readline(1024)
                try:
                    size = int(line.split(b";", 1)[0].strip(), 16)
                except ValueError:
                    self.deny(400, "bad chunked body")
                    return None
                if size == 0:
                    # Trailers, up to the blank line.
                    for _ in range(MAX_HEADERS):
                        if self.rfile.readline(MAX_HEADER_BYTES) in (b"\r\n", b"\n", b""):
                            break
                    return b"".join(parts)
                total += size
                if total > MAX_BODY:
                    self.deny(413, "request body too large")
                    return None
                parts.append(self.rfile.read(size))
                self.rfile.readline(4)
        length = self.headers.get("Content-Length")
        if length is None:
            return b""
        if not length.isdigit():
            self.deny(400, "bad Content-Length")
            return None
        if int(length) > MAX_BODY:
            self.deny(413, "request body too large")
            return None
        return self.rfile.read(int(length))

    def forward(self):
        self.close_connection = True
        if len(self.headers) > MAX_HEADERS or sum(
                len(k) + len(v) for k, v in self.headers.items()) > MAX_HEADER_BYTES:
            self.deny(431, "too many or too large headers")
            return
        if len(self.path) > MAX_PATH:
            self.deny(414, "path too long")
            return
        path, _, query = self.path.partition("?")
        if not any(self.command == m and rx.fullmatch(path) for m, rx in FORWARDED):
            self.deny(403, "not forwarded")
            return
        body = self.read_body()
        if body is None:
            return

        srv = self.server
        params = [(k, v) for k, v in urllib.parse.parse_qsl(query, keep_blank_values=True)
                  if k.lower() not in CREDENTIAL_PARAMS]
        target = srv.upstream_prefix + path
        if params:
            target += "?" + urllib.parse.urlencode(params)

        drop = set(HOP_BY_HOP) | CREDENTIAL_HEADERS
        drop |= {h.strip().lower() for h in self.headers.get("Connection", "").split(",")}
        headers = {}
        for k, v in self.headers.items():
            lk = k.lower()
            if lk in drop or lk.startswith("x-goog-iam-") or lk == "accept-encoding":
                continue
            headers[k] = v
        headers["Host"] = srv.upstream_host if srv.upstream_port == 443 \
            else f"{srv.upstream_host}:{srv.upstream_port}"
        headers["Accept-Encoding"] = "identity"
        headers["x-goog-api-key"] = srv.api_key
        if self.command == "POST" or body:
            headers["Content-Length"] = str(len(body))

        conn = http.client.HTTPSConnection(
            srv.upstream_host, srv.upstream_port, timeout=UPSTREAM_TIMEOUT,
            context=srv.tls)
        try:
            conn.request(self.command, target, body=body or None, headers=headers)
            resp = conn.getresponse()
        except (OSError, http.client.HTTPException) as e:
            conn.close()
            srv.logger.line(f"upstream error: {type(e).__name__}")
            self.deny(502, "upstream unreachable")
            return
        try:
            self.relay(resp)
        except (OSError, http.client.HTTPException):
            pass
        finally:
            conn.close()

    def relay(self, resp):
        """Pass the response back as it arrives: chunked, flushed per read."""
        self.send_response(resp.status, resp.reason)
        for k, v in resp.getheaders():
            if k.lower() in HOP_BY_HOP or k.lower() == "set-cookie":
                continue
            self.send_header(k, v)
        self.send_header("Transfer-Encoding", "chunked")
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.flush()
        while True:
            data = resp.read1(CHUNK)
            if not data:
                break
            self.wfile.write(b"%x\r\n%s\r\n" % (len(data), data))
            self.wfile.flush()
        self.wfile.write(b"0\r\n\r\n")
        self.wfile.flush()


class Server(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
    daemon_threads = True


def serve(args):
    key, upstream = read_env_file(args.env_file)
    host, port, prefix = parse_upstream(upstream)
    if len(args.socket.encode()) >= 108:
        fail(f"socket path too long for a unix socket: {args.socket}")
    try:
        os.setsid()
    except OSError:
        pass
    try:
        if stat.S_ISSOCK(os.lstat(args.socket).st_mode):
            os.unlink(args.socket)
    except FileNotFoundError:
        pass
    logger = Logger(args.log)
    old_umask = os.umask(0o077)
    try:
        server = Server(args.socket, Handler)
    finally:
        os.umask(old_umask)
    server.api_key = key
    server.upstream_host, server.upstream_port = host, port
    server.upstream_prefix = prefix
    server.tls = ssl.create_default_context()
    server.logger = logger
    server.slots = threading.BoundedSemaphore(MAX_CLIENTS)
    del key

    stop = threading.Event()
    for sig in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT):
        signal.signal(sig, lambda *_: stop.set())
    threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.5},
                     daemon=True).start()
    logger.line(f"listening; upstream https://{host}:{port}{prefix}")
    while not stop.wait(1):
        if args.watch_pid:
            try:
                os.kill(args.watch_pid, 0)
            except ProcessLookupError:
                logger.line("the runner is gone; stopping")
                break
            except PermissionError:
                pass
    try:
        os.unlink(args.socket)
    except OSError:
        pass
    logger.line("stopped")
    # Daemon threads may be mid-stream; nothing they hold must outlive this.
    os._exit(0)


def proxy_alive(path):
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(2)
    try:
        s.connect(path)
        return True
    except OSError:
        return False
    finally:
        s.close()


def descendants(root):
    """Every live descendant of root, from `ps` (Linux and macOS alike)."""
    try:
        out = subprocess.run(["ps", "-A", "-o", "pid=", "-o", "ppid="],
                             capture_output=True, text=True, check=False).stdout
    except OSError:
        return []
    children = {}
    for line in out.splitlines():
        parts = line.split()
        if len(parts) == 2 and parts[0].isdigit() and parts[1].isdigit():
            children.setdefault(int(parts[1]), []).append(int(parts[0]))
    found, todo = [], [root]
    while todo:
        for c in children.get(todo.pop(), []):
            found.append(c)
            todo.append(c)
    return found


def signal_tree(root, sig):
    for pid in [root] + descendants(root):
        try:
            os.kill(pid, sig)
        except OSError:
            pass


def guard(args):
    cmd = args.command
    if cmd and cmd[0] == "--":
        cmd = cmd[1:]
    if not cmd:
        fail("guard needs a command after --")

    def proxy_gone():
        print(f"fork-sandbox-agy-proxy: the per-run Gemini key proxy "
              f"({args.socket}) is not answering; stopping this agy leg.",
              file=sys.stderr, flush=True)
        try:
            with open(args.dead_marker, "a", encoding="utf-8"):
                pass
        except OSError:
            pass

    if not proxy_alive(args.socket) and not proxy_alive(args.socket):
        proxy_gone()
        return 1
    # Same process group as the runner, on purpose: `fork-sandbox stop`
    # signals that group, and the leg must get those signals directly, as
    # every other harness's leg does.
    child = subprocess.Popen(cmd)

    def pass_on(signum, _frame):
        try:
            os.kill(child.pid, signum)
        except OSError:
            pass

    for sig in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT):
        signal.signal(sig, pass_on)
    misses = 0
    while True:
        try:
            rc = child.wait(timeout=2)
            return 128 - rc if rc < 0 else rc
        except subprocess.TimeoutExpired:
            pass
        misses = 0 if proxy_alive(args.socket) else misses + 1
        if misses >= 2:
            proxy_gone()
            signal_tree(child.pid, signal.SIGTERM)
            try:
                child.wait(timeout=10)
            except subprocess.TimeoutExpired:
                pass
            signal_tree(child.pid, signal.SIGKILL)
            try:
                child.wait(timeout=10)
            except subprocess.TimeoutExpired:
                pass
            return 1


def main():
    if len(sys.argv) > 1 and sys.argv[1] in ("-h", "--help"):
        print(__doc__)
        return 0
    ap = argparse.ArgumentParser(add_help=False)
    sub = ap.add_subparsers(dest="mode", required=True)
    s = sub.add_parser("serve")
    s.add_argument("--env-file", required=True)
    s.add_argument("--socket", required=True)
    s.add_argument("--log", required=True)
    s.add_argument("--watch-pid", type=int, default=0)
    g = sub.add_parser("guard")
    g.add_argument("--socket", required=True)
    g.add_argument("--dead-marker", required=True)
    g.add_argument("command", nargs=argparse.REMAINDER)
    args = ap.parse_args()
    if args.mode == "serve":
        serve(args)
        return 0
    return guard(args)


if __name__ == "__main__":
    sys.exit(main())
