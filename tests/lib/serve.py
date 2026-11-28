"""Serve one TS file over HTTP at its own bitrate (a stand-in for a live stream).

Usage: python3 -I serve.py <file.ts> <duration_s> <port_file>
Every GET streams the whole file from the start, throttled to size/duration.
"""
import http.server
import socketserver
import sys
import time

path, duration, port_file = sys.argv[1], float(sys.argv[2]), sys.argv[3]
data = open(path, "rb").read()
rate = len(data) / duration  # bytes per second
CHUNK = 16 * 1024


class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.send_header("Content-Type", "video/mp2t")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        start = time.monotonic()
        sent = 0
        try:
            while sent < len(data):
                self.wfile.write(data[sent:sent + CHUNK])
                sent += CHUNK
                ahead = sent / rate - (time.monotonic() - start)
                if ahead > 0:
                    time.sleep(ahead)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def log_message(self, *a):
        pass


class S(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True


srv = S(("127.0.0.1", 0), H)
open(port_file, "w").write(str(srv.server_address[1]))
srv.serve_forever()
