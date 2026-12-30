"""Serves argv[1]. Cuts the first two responses short, like a mirror that drops long downloads. Prints its port."""
import http.server, re, sys
data = open(sys.argv[1], 'rb').read(); served = 0
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        global served
        served += 1
        if self.path == '/html':
            self.send_response(200); self.send_header('Content-Type', 'text/html'); self.end_headers(); self.wfile.write(b'<p>Pick a mirror'); return
        m = re.match(r'bytes=(\d+)-', self.headers.get('Range', '')); at = int(m[1]) if m and self.path != '/norange' else 0
        self.send_response(206 if at else 200)
        self.send_header('Content-Type', 'application/zip'); self.send_header('Content-Length', str(len(data) - at)); self.end_headers()
        body = data[at:]
        self.wfile.write(body[:len(data) // 3] if served <= 2 else body)
    def log_message(self, *a): pass
s = http.server.HTTPServer(('127.0.0.1', 0), H); print(s.server_port, flush=True); s.serve_forever()
