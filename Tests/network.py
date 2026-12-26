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

with interrupted_stream() as url:
    subprocess.run(["swift", "test"], check=True, env={**os.environ, "FP_TEST_INTERRUPTED": url})
