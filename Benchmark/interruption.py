"""One reproducible delivery gap. Only serve the generated transport stream."""
from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import subprocess
from threading import Thread
import time

CLIP = Path(__file__).resolve().parents[1] / "Demo/Media/h264.ts"
GAP = 4


@contextmanager
def interrupted_stream(host="127.0.0.1", gap=GAP):
    # The fixture has one key frame per second. Split before the third so
    # changes to the encoder bitrate cannot change the outage position.
    packets = json.loads(subprocess.check_output([
        "ffprobe", "-v", "error", "-select_streams", "v:0", "-show_packets",
        "-show_entries", "packet=pos,flags", "-of", "json", CLIP]))["packets"]
    split = [int(p["pos"]) for p in packets if "K" in p["flags"]][2]
    data = CLIP.read_bytes()

    class Fixture(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def do_GET(self):
            if self.path != "/interrupted.ts":
                self.send_error(404)
                return
            self.send_response(200)
            self.send_header("Content-Type", "video/mp2t")
            self.send_header("Transfer-Encoding", "chunked")
            self.end_headers()

            def chunk(block):
                self.wfile.write(f"{len(block):x}\r\n".encode() + block + b"\r\n")
                self.wfile.flush()

            chunk(data[:split])
            time.sleep(gap)
            chunk(data[split:])
            chunk(b"")

    with ThreadingHTTPServer((host, 0), Fixture) as server:
        Thread(target=server.serve_forever, daemon=True).start()
        try:
            yield f"http://{host}:{server.server_port}/interrupted.ts"
        finally:
            server.shutdown()


def check(row, gap):
    # Confirm that startup preceded the gap, then require *both* signals to
    # keep moving until the end of observation. A long forced hold is a stall
    # by the normal measurement rule even when the player fully recovers.
    if row.get("pixelCheck") is not True:
        raise ValueError("Install a benchmark build supporting the moving-pattern probe")
    if row.get("motionMs", 10000) >= 1000 or row.get("clockMs", 10000) >= 1000:
        raise ValueError("Playback did not start promptly")
    if min(row.get("lastVideoMs", 0), row.get("lastClockMs", 0)) < row["observedMs"] - 300:
        raise ValueError("Missing video or clock progress after delivery resumed")
    if gap == GAP:
        if row.get("rebuffers") != 1 or row["status"] != "stalled" or min(
                row["longestClockGapMs"], row["longestVideoGapMs"]) < 1500:
            raise ValueError("Expected one clock hold through the long interruption")
    elif row.get("rebuffers") != 0 or row["status"] != "played":
        raise ValueError("Short interruption exhausted the buffer")
