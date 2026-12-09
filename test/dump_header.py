#!/usr/bin/env python3
"""A download that also asks for the response headers must still use aria2c.

Since Homebrew 486f3774 ("Read archive filenames from the download response"),
a plain download passes --dump-header <file> next to --output <file> and then
parses the last response block in that file for content-disposition and
content-length. The shim has to keep the body on aria2c and leave a real header
chain behind, and it has to hand the whole request to curl when it cannot -
never fabricate headers Homebrew would parse as fact.
"""
import http.server
import os
import re
import subprocess
import tempfile
import threading
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DATA = os.urandom(256 * 1024)
FILENAME = "aria2-dump-header.tar.gz"


class Server(http.server.ThreadingHTTPServer):
    daemon_threads = False

    def handle_error(self, request, client_address):
        pass


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    # 200 answers HEAD normally; 405 reproduces a server that refuses it.
    head_status = 200
    head_has_disposition = True

    def log_message(self, format, *args):
        pass

    def _send_headers(self, code, length, start=None, end=None, include_disposition=True):
        self.send_response(code)
        self.send_header("Content-Type", "application/octet-stream")
        if include_disposition:
            self.send_header("Content-Disposition", f'attachment; filename="{FILENAME}"')
        if start is None:
            self.send_header("Content-Length", str(length))
        else:
            self.send_header("Content-Range", f"bytes {start}-{end}/{len(DATA)}")
            self.send_header("Content-Length", str(end - start + 1))
        self.end_headers()

    def do_HEAD(self):
        if type(self).head_status != 200:
            self.send_response(type(self).head_status)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        self._send_headers(200, len(DATA), include_disposition=type(self).head_has_disposition)

    def do_GET(self):
        start, end = 0, len(DATA) - 1
        requested = self.headers.get("Range")
        if requested:
            first, last = requested.removeprefix("bytes=").split("-", 1)
            start = int(first)
            if last:
                end = min(int(last), end)
            self._send_headers(206, len(DATA), start, end)
        else:
            self._send_headers(200, len(DATA))
        try:
            self.wfile.write(DATA[start:end + 1])
        except (BrokenPipeError, ConnectionResetError):
            pass


def last_response(text):
    """Parse the header dump the way Homebrew does: keep the final response."""
    matches = list(re.finditer(r"(?im)^HTTP/[\d.]+\s+(\d{3})[^\r\n]*\r?\n", text))
    assert matches, f"header dump contains no HTTP response: {text!r}"
    headers = {}
    for line in text[matches[-1].end():].splitlines():
        if not line.strip():
            break
        key, _, value = line.partition(":")
        headers[key.strip().lower()] = value.strip()
    return int(matches[-1].group(1)), headers


def download(head_status, head_has_disposition=True):
    """Run the shim with the argument list Homebrew builds for such a download."""
    Handler.head_status = head_status
    Handler.head_has_disposition = head_has_disposition
    server = Server(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        with tempfile.TemporaryDirectory() as directory:
            # Homebrew's cache naming: <url hash>--<basename>.incomplete
            output = Path(directory) / ("0" * 64 + "--archive.tar.gz.incomplete")
            dump = Path(directory) / "download-headers"
            env = {k: v for k, v in os.environ.items()
                   if k.lower() not in ("http_proxy", "https_proxy", "all_proxy", "no_proxy")}
            env.update(HOMEBREW_BREW_CURL_ARIA2_CONNECTIONS="2",
                       HOMEBREW_BREW_CURL_ARIA2_DEBUG="1")
            result = subprocess.run(
                [str(ROOT / "libexec/curl-aria2"),
                 "--disable", "--cookie", "/dev/null", "--globoff", "--show-error",
                 "--fail", "--progress-bar", "--silent", "--retry", "3",
                 "--remote-time", "--location",
                 "--output", str(output),
                 "--dump-header", str(dump),
                 f"http://127.0.0.1:{server.server_port}/download"],
                env=env, capture_output=True, text=True, timeout=120)
            return result, output.read_bytes() if output.exists() else b"", \
                dump.read_text(errors="replace") if dump.exists() else ""
    finally:
        server.shutdown()
        server.server_close()


# 1. Homebrew's shape: the header dump comes from the probe, the body from aria2c.
result, body, dumped = download(head_status=200)
assert result.returncode == 0, result.stdout + result.stderr
log = result.stdout + result.stderr
assert body == DATA, "downloaded file does not match the source"
assert "backend=aria2c ok" in log, log
assert "falling back to curl" not in log, log
assert "header-dump filled from the validated range probe" in log, log
status, headers = last_response(dumped)
assert status == 200, (status, dumped)
assert headers.get("content-length") == str(len(DATA)), headers
assert FILENAME in headers.get("content-disposition", ""), headers

# 2. When the header chain cannot be obtained, curl must serve the whole
#    request instead of the shim inventing a response block.
result, body, dumped = download(head_status=405)
assert result.returncode == 0, result.stdout + result.stderr
log = result.stdout + result.stderr
assert body == DATA, "curl fallback did not download the file"
assert "backend=curl reason=header-dump-unavailable" in log, log
assert "backend=aria2c" not in log, log
status, headers = last_response(dumped)
assert status == 200, (status, dumped)
assert headers.get("content-length") == str(len(DATA)), headers
assert FILENAME in headers.get("content-disposition", ""), headers

# 3. A successful HEAD is insufficient when it omits metadata that the actual
#    GET provides. Verify the range response before passing its metadata to
#    Homebrew, then use curl to preserve the actual GET header dump.
result, body, dumped = download(head_status=200, head_has_disposition=False)
assert result.returncode == 0, result.stdout + result.stderr
log = result.stdout + result.stderr
assert body == DATA, "curl fallback did not download the file"
assert "backend=curl reason=header-dump-metadata-mismatch" in log, log
assert "backend=aria2c" not in log, log
status, headers = last_response(dumped)
assert status == 200, (status, dumped)
assert headers.get("content-length") == str(len(DATA)), headers
assert FILENAME in headers.get("content-disposition", ""), headers

print("PASS: --dump-header downloads stay on aria2c and fall back cleanly")
