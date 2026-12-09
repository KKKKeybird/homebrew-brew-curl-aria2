#!/usr/bin/env python3
"""aria2c must not authenticate with ~/.netrc, because curl does not.

aria2 enables netrc support by default; curl reads ~/.netrc only when asked with
-n/--netrc/--netrc-file. The shim runs aria2c with --no-netrc, so an origin that answers 401 gets no
credentials from the file. Requests that do carry credentials (curl's -n, or an
Authorization header) never reach aria2c: -n is an unknown option and an
explicit header takes the authenticated path, both covered by test/shim.bash and
test/tls_and_headers.py.
"""
import base64
import http.server
import os
import subprocess
import tempfile
import threading
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DATA = b"payload-for-the-netrc-test\n"
CREDENTIALS = base64.b64encode(b"user:secret").decode()
SEEN = []


class Server(http.server.ThreadingHTTPServer):
    daemon_threads = False

    def handle_error(self, request, client_address):
        pass


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, format, *args):
        pass

    def _authorized(self):
        got = self.headers.get("Authorization")
        SEEN.append(got)
        return got == f"Basic {CREDENTIALS}"

    def _challenge(self):
        self.send_response(401)
        self.send_header("WWW-Authenticate", 'Basic realm="netrc-test"')
        self.send_header("Content-Length", "0")
        self.end_headers()

    def do_HEAD(self):
        if not self._authorized():
            self._challenge()
            return
        self.send_response(200)
        self.send_header("Content-Length", str(len(DATA)))
        self.end_headers()

    def do_GET(self):
        if not self._authorized():
            self._challenge()
            return
        self.send_response(200)
        self.send_header("Content-Length", str(len(DATA)))
        self.end_headers()
        self.wfile.write(DATA)


def download(home, port):
    output = Path(home) / "out.bin"
    env = {k: v for k, v in os.environ.items()
           if k.lower() not in ("http_proxy", "https_proxy", "all_proxy", "no_proxy")}
    env.update(HOME=str(home), HOMEBREW_BREW_CURL_ARIA2_CONNECTIONS="2",
               HOMEBREW_BREW_CURL_ARIA2_DEBUG="1")
    SEEN.clear()
    result = subprocess.run(
        [str(ROOT / "libexec/curl-aria2"), "--silent", "--show-error", "--fail",
         "--location", "--output", str(output),
         f"http://127.0.0.1:{port}/file.bin"],
        env=env, capture_output=True, text=True, timeout=120)
    body = output.read_bytes() if output.exists() else b""
    return result, body, list(SEEN)


server = Server(("127.0.0.1", 0), Handler)
threading.Thread(target=server.serve_forever, daemon=True).start()
try:
    with tempfile.TemporaryDirectory() as directory:
        home = Path(directory) / "home"
        home.mkdir()
        netrc = home / ".netrc"
        netrc.write_text("machine 127.0.0.1 login user password secret\n")
        netrc.chmod(0o600)

        # 1. A 401 origin must stay unauthenticated: aria2c's success here would
        #    mean it read ~/.netrc, which curl would never do without -n.
        result, body, seen = download(home, server.server_port)
        log = result.stdout + result.stderr
        assert result.returncode != 0, "download authenticated from ~/.netrc:\n" + log
        assert body == b"", "a 401 response produced a file"
        assert "falling back to curl" in log, log
        assert not any(header for header in seen), seen
finally:
    server.shutdown()
    server.server_close()

print("PASS: ~/.netrc is ignored; a 401 origin receives no credentials")
