"""Isolated generated MPEG-TS controls. No file paths or providers exposed."""
from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import subprocess
from threading import Lock, Thread
import time

from Benchmark.interruption import CLIP


def key_offset():
    packets = json.loads(subprocess.check_output([
        "ffprobe", "-v", "error", "-select_streams", "v:0", "-show_packets",
        "-show_entries", "packet=pos,flags", "-of", "json", CLIP]))["packets"]
    return [int(p["pos"]) for p in packets if "K" in p["flags"]][2]


@contextmanager
def controls(host):
    data = CLIP.read_bytes()
    split = key_offset()
    shifted = subprocess.check_output([
        "ffmpeg", "-v", "error", "-i", CLIP, "-map", "0", "-c", "copy",
        "-output_ts_offset", "60", "-f", "mpegts", "pipe:1"])
    # Set the transport error indicator on one video packet between keyframes.
    corrupt = bytearray(data)
    for i in range(split + 188 * 30, len(data), 188):
        if (corrupt[i+1] & 31, corrupt[i+2]) == (1, 0):
            corrupt[i+1] |= 128
            break
    fixtures = {
        "/h264.ts": data,
        "/hevc.ts": CLIP.with_name("hevc.ts").read_bytes(),
        "/fields.ts": CLIP.with_name("tff.ts").read_bytes(),
        "/jump.ts": data[:split] + shifted,
        "/corrupt.ts": bytes(corrupt),
        "/reconnect.ts": data,
        "/throttle.ts": data,
    }
    attempts = 0
    lock = Lock()

    class Fixture(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *args):
            pass

        def do_GET(self):
            nonlocal attempts
            block = fixtures.get(self.path)
            if block is None:
                self.send_error(404)
                return
            self.send_response(200)
            self.send_header("Content-Type", "video/mp2t")
            self.send_header("Content-Length", str(len(block)))
            self.send_header("Connection", "close")
            self.end_headers()
            try:
                if self.path == "/reconnect.ts":
                    with lock:
                        attempts += 1
                        first = attempts == 1
                    if first:
                        self.wfile.write(block[:split])
                        return
                if self.path == "/throttle.ts":
                    # Burst the first GOP, cap at 64 KiB/s, then remove the cap.
                    start = split // 2
                    self.wfile.write(block[:start])
                    for i in range(24):
                        time.sleep(0.125)
                        self.wfile.write(block[start:start+8192])
                        start += 8192
                    block = block[start:]
                self.wfile.write(block)
            except (BrokenPipeError, ConnectionResetError):
                return

    with ThreadingHTTPServer((host, 0), Fixture) as server:
        Thread(target=server.serve_forever, daemon=True).start()
        try:
            yield [dict(id=path[1:-3], description="Generated " + path[1:-3], kindHint="mpegTransportStream",
                        isLive=True, finite=path != "/reconnect.ts", verifyMotion=True,
                        url=f"http://{host}:{server.server_port}{path}") for path in fixtures]
        finally:
            server.shutdown()


def validate(row):
    if row.get("schema") != 2 or not row.get("pixelCheck") or row["status"] not in ("played", "stalled"):
        raise ValueError("Missing video confirmation")
    if min(row.get("lastVideoMs", 0), row.get("lastClockMs", 0)) < row["observedMs"] - 350:
        raise ValueError("No motion or clock at observation end")
    if not row.get("pcmFrames") or row["peakQueueBytes"] > 4 * 1024 * 1024:
        raise ValueError("Missing PCM or unbounded queue")
    if row["id"] == "reconnect" and row.get("retries") != 1:
        raise ValueError("Expected one reconnect")
    if row["id"] == "fields" and not row.get("deinterlacing"):
        raise ValueError("Expected field processing")
    if row["id"] == "jump" and not row.get("jumps"):
        raise ValueError("Expected timestamp repair")
    if row["id"] == "corrupt" and not row.get("corruptPackets"):
        raise ValueError("Expected a discarded packet")
    if row["id"] in ("h264", "hevc", "fields") and (row["status"] != "played" or row["rebuffers"]):
        raise ValueError("Clean control stalled")


def validate_switches(row, count):
    values = row.get("switchMs", [])
    if row["status"] != "played" or len(values) != count or not all(v > 0 for v in values):
        raise ValueError("One or more switches failed")
