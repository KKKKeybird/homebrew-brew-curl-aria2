#!/usr/bin/env python3
"""A user's aria2.conf must not reach Homebrew's downloads.

aria2c reads $XDG_CONFIG_HOME/aria2/aria2.conf (or ~/.aria2/aria2.conf) unless it is
told not to. The shim runs it with --no-conf, so a config that adds headers, replaces
the user agent, injects a proxy or logs URLs must have no effect: curl's arguments
and the inherited proxy environment decide the request.
"""
import http.server
import os
import socket
import subprocess
import tempfile
import threading
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DATA = os.urandom(512 * 1024)
SEEN = []


class Server(http.server.ThreadingHTTPServer):
    daemon_threads = False

    def handle_error(self, request, client_address):
        pass


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, format, *args):
        pass

    def do_HEAD(self):
        self.send_response(200)
        self.send_header("Content-Length", str(len(DATA)))
        self.end_headers()

    def do_GET(self):
        SEEN.append({k.lower(): v for k, v in self.headers.items()})
        start, end = 0, len(DATA) - 1
        requested = self.headers.get("Range")
        if requested:
            first, last = requested.removeprefix("bytes=").split("-", 1)
            start = int(first)
            if last:
                end = min(int(last), end)
            self.send_response(206)
            self.send_header("Content-Range", f"bytes {start}-{end}/{len(DATA)}")
        else:
            self.send_response(200)
        self.send_header("Content-Length", str(end - start + 1))
        self.end_headers()
        try:
            self.wfile.write(DATA[start:end + 1])
        except (BrokenPipeError, ConnectionResetError):
            pass


def write_config(path, log_path, proxy_port):
    path.write_text(
        "header=X-From-Aria2-Conf: 1\n"
        "user-agent=aria2-conf-ua\n"
        f"log={log_path}\n"
        f"all-proxy=http://127.0.0.1:{proxy_port}\n"
    )


# Keep the proxy port reserved without listening. If aria2 loads the
# configuration, connecting to the proxy fails instead of reaching the origin.
with tempfile.TemporaryDirectory() as directory, socket.socket() as proxy:
    proxy.bind(("127.0.0.1", 0))
    home = Path(directory) / "home"
    (home / ".aria2").mkdir(parents=True)
    aria2_log = Path(directory) / "aria2-conf.log"
    write_config(home / ".aria2/aria2.conf", aria2_log, proxy.getsockname()[1])
    output = Path(directory) / ("a" * 64 + "--file.incomplete")

    server = Server(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        env = {k: v for k, v in os.environ.items()
               if k.lower() not in ("http_proxy", "https_proxy", "all_proxy", "no_proxy", "xdg_config_home")}
        env.update(HOME=str(home),
                   HOMEBREW_DOWNLOAD_CONCURRENCY="2",
                   HOMEBREW_BREW_CURL_ARIA2_CONNECTIONS="2",
                   HOMEBREW_BREW_CURL_ARIA2_DEBUG="1")
        result = subprocess.run(
            [str(ROOT / "libexec/curl-aria2"), "--silent", "--location",
             "--retry", "0", "--output", str(output), f"http://127.0.0.1:{server.server_port}/file"],
            env=env, capture_output=True, text=True, timeout=120)
        assert result.returncode == 0, result.stdout + result.stderr
        assert output.read_bytes() == DATA, "downloaded file does not match the source"
    finally:
        server.shutdown()
        server.server_close()

    diagnostics = result.stdout + result.stderr
    assert "backend=aria2c ok" in diagnostics, diagnostics
    assert "falling back to curl" not in diagnostics, diagnostics
    assert SEEN, "no request reached the server"
    assert not any("x-from-aria2-conf" in request for request in SEEN), SEEN
    assert not any(request.get("user-agent") == "aria2-conf-ua" for request in SEEN), SEEN
    assert not aria2_log.exists(), "aria2.conf log option was honoured"

print("PASS: aria2.conf is ignored (headers, user agent, proxy and log)")
