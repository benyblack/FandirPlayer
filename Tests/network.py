"""Exercise the FFmpeg HTTP path over loopback without contacting a provider."""
from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
import subprocess
from threading import Thread

with ThreadingHTTPServer(("127.0.0.1", 0), partial(SimpleHTTPRequestHandler, directory="Demo/Media")) as server:
    Thread(target=server.serve_forever, daemon=True).start()
    try:
        base = f"http://127.0.0.1:{server.server_port}"
        subprocess.run([".build/reader-test", f"{base}/h264.ts", f"{base}/hevc.mkv"], check=True)
    finally:
        server.shutdown()
