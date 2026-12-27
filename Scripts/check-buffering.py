#!/usr/bin/env python3
"""Exercise live pause and recovery through the real tvOS renderer."""
import argparse
import ipaddress
import json
from pathlib import Path
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(root))
from Benchmark.interruption import CLIP, GAP, check, interrupted_stream


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--apple-tv", required=True)
    parser.add_argument("--host", type=ipaddress.IPv4Address, required=True,
                        help="This Mac's LAN IPv4 address, reachable from the TV")
    args = parser.parse_args()
    if args.host.is_unspecified or args.host.is_multicast or not args.host.is_private:
        parser.error("Provide a specific local interface address")
    if not CLIP.exists():
        subprocess.run([root / "Scripts/fixtures.sh"], check=True)
    for gap in (1, GAP):
        with tempfile.TemporaryDirectory() as d, interrupted_stream(str(args.host), gap) as url:
            suite = Path(d) / "control.json"
            suite.write_text(json.dumps([dict(id=f"gap-{gap}s", description="Interrupted TS", isLive=True, finite=True, verifyMotion=True,
                                              kindHint="mpegTransportStream", url=url)]))
            log = subprocess.check_output([sys.executable, root / "Scripts/benchmark.py", suite,
                                           "--apple-tv", args.apple_tv, "--fandir-only"], text=True)
            print(log, flush=True)
            row = json.loads(Path(log.splitlines()[0]).read_text())
            check(row, gap)
            print(f"{gap}s interruption passed, {row['rebuffers']} rebuffers, "
                  f"longest clock gap {row['longestClockGapMs']} ms", flush=True)


if __name__ == "__main__":
    main()
