#!/usr/bin/env python3
"""Verify the three video probes on loopback before interpreting external failures."""
import functools
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import subprocess
import sys
import tempfile
from threading import Thread

root = Path(__file__).resolve().parents[1]
clip = root / "Demo/Media/h264.ts"
if not clip.exists():
    subprocess.run([root / "Scripts/fixtures.sh"], check=True)


class Quiet(SimpleHTTPRequestHandler):
    def log_message(self, *args):
        pass


with tempfile.TemporaryDirectory() as folder:
    tmp = Path(folder)
    subprocess.run(["ffmpeg", "-v", "error", "-stream_loop", "2", "-i", clip, "-c", "copy",
                    "-f", "hls", "-hls_time", "2", "-hls_list_size", "0", tmp / "local.m3u8"], check=True)
    (tmp / "local.ts").write_bytes(clip.read_bytes())
    handler = functools.partial(Quiet, directory=folder)
    with ThreadingHTTPServer(("127.0.0.1", 0), handler) as server:
        Thread(target=server.serve_forever, daemon=True).start()
        base = f"http://127.0.0.1:{server.server_port}"
        suite = tmp / "suite.json"
        suite.write_text(json.dumps([
            dict(id="control-ts", isLive=True, description="Control TS", kindHint="mpegTransportStream", url=base + "/local.ts"),
            dict(id="control-hls", description="Control HLS", kindHint="hls", url=base + "/local.m3u8")
        ]))
        try:
            result = subprocess.run([sys.executable, root / "Scripts/benchmark.py", suite,
                                     "--watch", "2", "--gap", "0.5", "--timeout", "6"],
                                    check=True, text=True, stdout=subprocess.PIPE)
        finally:
            server.shutdown()
        print(result.stdout)
        log = Path(result.stdout.splitlines()[0])
        successes = {(row["id"], row["engine"]) for row in map(json.loads, log.read_text().splitlines())
                     if row["status"] == "played"}
        required = {("control-ts", "fandir"), ("control-ts", "vlc"), ("control-hls", "avplayer")}
        if required - successes:
            sys.exit(f"Review probe failures: {sorted(required - successes)}")
