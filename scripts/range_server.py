#!/usr/bin/env python3
"""Tiny HTTP server with Range + optional Basic auth + bandwidth throttle, for FuseCore network-input tests.
usage: range_server.py ROOT [--port 8099] [--auth user:pass] [--kbps 0]"""
import argparse, base64, os, sys, time, urllib.parse
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler

ap = argparse.ArgumentParser(); ap.add_argument("root"); ap.add_argument("--port", type=int, default=8099)
ap.add_argument("--auth"); ap.add_argument("--kbps", type=int, default=0)
args = ap.parse_args()
ROOT = os.path.abspath(args.root)

class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        if args.auth:
            want = "Basic " + base64.b64encode(args.auth.encode()).decode()
            if self.headers.get("Authorization") != want:
                self.send_response(401); self.send_header("WWW-Authenticate", 'Basic realm="t"'); self.end_headers(); return
        path = os.path.join(ROOT, urllib.parse.unquote(self.path.split("?")[0]).lstrip("/"))
        if not os.path.isfile(path): self.send_response(404); self.end_headers(); return
        size = os.path.getsize(path); start, end = 0, size - 1; status = 200
        rng = self.headers.get("Range")
        if rng and rng.startswith("bytes="):
            a, b = rng[6:].split("-"); start = int(a) if a else size - int(b); end = int(b) if (a and b) else size - 1
            end = min(end, size - 1); status = 206
        self.send_response(status)
        self.send_header("Accept-Ranges", "bytes"); self.send_header("Content-Length", str(end - start + 1))
        if status == 206: self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
        self.end_headers()
        with open(path, "rb") as f:
            f.seek(start); left = end - start + 1
            while left > 0:
                chunk = f.read(min(65536, left))
                if not chunk: break
                try: self.wfile.write(chunk)
                except (BrokenPipeError, ConnectionResetError): return
                left -= len(chunk)
                if args.kbps: time.sleep(len(chunk) / (args.kbps * 1024))

print(f"serving {ROOT} on :{args.port}", flush=True)
ThreadingHTTPServer(("127.0.0.1", args.port), H).serve_forever()
