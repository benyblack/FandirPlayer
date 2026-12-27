"""Loopback HTTP controls, including a reproducible live network interruption."""
import os
from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import subprocess
import sys
import time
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
        if self.path == "/paced-hevc.ts":
            # Pace the six-second variable bitrate clip by bytes, just as
            # a constant-rate transport would. Signal clean EOF with an explicit length.
            data = Path("Demo/Media/hevc.ts").read_bytes()
            self.send_response(200)
            self.send_header("Content-Type", "video/mp2t")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            start = time.monotonic()
            for offset in range(0, len(data), 7 * 188):
                # Release a short burst after a 150 ms delivery gap near
                # the second GOP boundary. Keep total stream duration fixed.
                at = 6 * offset / len(data)
                deadline = start + (2.15 if 2 <= at < 2.15 else at)
                time.sleep(max(0, deadline - time.monotonic()))
                self.wfile.write(data[offset:offset + 7 * 188])
            return
        if self.path == "/offline":
            self.send_error(503)
            return
        super().do_GET()


with interrupted_stream() as url, ThreadingHTTPServer(("127.0.0.1", 0), partial(Controls, directory=".build/controls")) as server:
    Thread(target=server.serve_forever, daemon=True).start()
    base = f"http://127.0.0.1:{server.server_port}"
    subprocess.run([".build/reader-test", f"{base}/index.m3u8"], check=True)
    subprocess.run(["swift", "test"], check=True, env={**os.environ, "FP_TEST_INTERRUPTED": url, "FP_TEST_FAILURE": base + "/offline",
        "FP_TEST_PACED_HEVC": base + "/paced-hevc.ts", "FP_TEST_FIELDS": base + "/fields.m3u8"})
