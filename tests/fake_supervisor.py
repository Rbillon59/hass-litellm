import json
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

TOKEN = "test-supervisor-token"
saved = {}


class Handler(BaseHTTPRequestHandler):
    def do_POST(self):
        if self.path != "/addons/self/options" or self.headers.get("Authorization") != f"Bearer {TOKEN}":
            self._send(401, {"result": "error", "message": "unauthorized"})
            return
        saved.update(json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0)))))
        self._send(200, {"result": "ok", "data": {}})

    def do_GET(self):
        self._send(200, saved)

    def _send(self, status, payload):
        data = json.dumps(payload).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *args):
        pass


ThreadingHTTPServer(("0.0.0.0", 8000), Handler).serve_forever()
