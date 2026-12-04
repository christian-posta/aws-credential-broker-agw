# Fake Credential Broker + fake SaaS for check C7. No AWS.
#   POST /oauth2/token -> {"accessToken": "sha256:<hex of the exact body bytes received>"}; counts calls
#   GET  /orders       -> echoes the Authorization header the gateway injected
#   GET  /count        -> number of broker calls so far
import hashlib, http.server, json
calls = 0
class H(http.server.BaseHTTPRequestHandler):
    def _send(self, code, obj):
        b = json.dumps(obj).encode()
        self.send_response(code); self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(b))); self.end_headers(); self.wfile.write(b)
    def do_POST(self):
        global calls
        calls += 1
        body = self.rfile.read(int(self.headers.get("content-length", 0)))
        self._send(200, {"accessToken": "sha256:" + hashlib.sha256(body).hexdigest()})
    def do_GET(self):
        if self.path == "/count":
            return self._send(200, {"calls": calls})
        self._send(200, {"upstream_saw_authorization": self.headers.get("authorization")})
    def log_message(self, *a): pass
http.server.ThreadingHTTPServer(("0.0.0.0", 8080), H).serve_forever()
