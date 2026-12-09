"""Job-local transport for a sandboxed XCUITest runner's native PNG requests."""

import hmac
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
import secrets
import signal
import subprocess
import sys
import tempfile

helper, directory = map(Path, sys.argv[1:])
token = secrets.token_urlsafe(32)


class CaptureHandler(BaseHTTPRequestHandler):
    def do_POST(self):
        if self.path != "/capture":
            self.send_error(404)
            return
        authorization = self.headers.get("Authorization", "").encode("utf-8")
        if not hmac.compare_digest(authorization, f"Bearer {token}".encode()):
            self.send_error(403)
            return
        if self.headers.get("Transfer-Encoding") or self.headers.get("Content-Length", "0") != "0":
            self.send_error(400)
            return
        try:
            with tempfile.TemporaryDirectory(dir=directory) as temp:
                output = Path(temp) / "window.png"
                result = subprocess.run([helper, output], capture_output=True, timeout=25)
                log = (result.stdout + result.stderr).decode(errors="replace").strip()
                if log:
                    print(log)
                if result.returncode:
                    raise RuntimeError(log or f"capture helper exited with {result.returncode}")
                body = output.read_bytes()
                if not body.startswith(b"\x89PNG\r\n\x1a\n"):
                    raise RuntimeError("capture helper did not write an original PNG")
        except (OSError, RuntimeError, subprocess.TimeoutExpired) as error:
            self.reply(500, "text/plain; charset=utf-8", str(error).encode("utf-8"))
        else:
            self.reply(200, "image/png", body)

    def reply(self, status, content_type, body):
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)


signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
with HTTPServer(("127.0.0.1", 0), CaptureHandler) as server:
    ready = directory / "ready.tmp"
    ready.write_text(f"{server.server_port} {token}\n")
    ready.replace(directory / "ready")
    server.serve_forever()
