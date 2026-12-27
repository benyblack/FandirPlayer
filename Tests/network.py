"""Loopback HTTP controls, including a reproducible live network interruption."""
import os
from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import subprocess
import sys
from threading import Thread

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from Benchmark.interruption import interrupted_stream

with ThreadingHTTPServer(("127.0.0.1", 0), partial(SimpleHTTPRequestHandler, directory="Demo/Media")) as server:
    Thread(target=server.serve_forever, daemon=True).start()
    try:
        base = f"http://127.0.0.1:{server.server_port}"
        subprocess.run([".build/reader-test", f"{base}/h264.ts", f"{base}/hevc.mkv"], check=True)
    finally:
        server.shutdown()

class Controls(SimpleHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/offline":
            self.send_error(503)
            return
        super().do_GET()


with interrupted_stream() as url, ThreadingHTTPServer(("127.0.0.1", 0), partial(Controls, directory=".build/controls")) as server:
    Thread(target=server.serve_forever, daemon=True).start()
    base = f"http://127.0.0.1:{server.server_port}"
    subprocess.run([".build/reader-test", f"{base}/index.m3u8"], check=True)
    subprocess.run(["swift", "test"], check=True, env={**os.environ, "FP_TEST_INTERRUPTED": url, "FP_TEST_FAILURE": base + "/offline",
        "FP_TEST_FIELDS": base + "/fields.m3u8"})
