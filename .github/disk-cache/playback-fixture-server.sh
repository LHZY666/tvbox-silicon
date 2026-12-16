#!/bin/bash
set -euo pipefail
exec python3 -u - "$@" <<'PY'
import json
import pathlib
import re
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse

root = pathlib.Path(sys.argv[1])
port = int(sys.argv[2])
base = f'http://127.0.0.1:{port}'

class Handler(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'

    def send(self, body, mime):
        self.send_response(200)
        self.send_header('Content-Type', mime)
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_HEAD(self):
        self.media(head=True)

    def do_GET(self):
        path = urlparse(self.path).path
        if path == '/config.json':
            return self.send(json.dumps({'sites': [], 'lives': [{'name': 'Disk cache smoke', 'url': base + '/live.m3u'}]}).encode(), 'application/json')
        if path == '/live.m3u':
            return self.send(f'#EXTM3U\n#EXTINF:-1,Live MP4 smoke\n{base}/clip.mp4?live=1\n#EXTINF:-1,Live MKV smoke\n{base}/clip.mkv?live=1\n'.encode(), 'audio/x-mpegurl')
        self.media(head=False)

    def media(self, head):
        path = urlparse(self.path).path
        if path not in ('/clip.mp4', '/clip.mkv'):
            self.send_error(404)
            return
        media = root / path.lstrip('/')
        size = media.stat().st_size
        match = re.fullmatch(r'bytes=(\d+)-(\d*)', self.headers.get('Range', ''))
        start = int(match[1]) if match else 0
        end = min(int(match[2]) if match and match[2] else size - 1, size - 1)
        if start >= size:
            self.send_response(416)
            self.send_header('Content-Range', f'bytes */{size}')
            self.send_header('Content-Length', '0')
            self.end_headers()
            return
        self.send_response(206 if match else 200)
        self.send_header('Content-Type', 'video/mp4' if path.endswith('.mp4') else 'video/x-matroska')
        self.send_header('Accept-Ranges', 'bytes')
        self.send_header('Content-Length', str(end - start + 1))
        if match:
            self.send_header('Content-Range', f'bytes {start}-{end}/{size}')
        self.end_headers()
        if head:
            return
        try:
            with media.open('rb') as stream:
                stream.seek(start)
                remaining = end - start + 1
                while remaining:
                    data = stream.read(min(65536, remaining))
                    if not data:
                        break
                    self.wfile.write(data)
                    self.wfile.flush()
                    remaining -= len(data)
                    time.sleep(.005)
        except (BrokenPipeError, ConnectionResetError):
            pass

ThreadingHTTPServer(('127.0.0.1', port), Handler).serve_forever()
PY
