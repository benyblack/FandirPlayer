#!/usr/bin/env python3
"""Verify decoder, transport and channel lifecycle on a signed Apple TV build."""
import argparse
import ipaddress
import json
from pathlib import Path
import statistics
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(root))
from Benchmark.reliability import controls, validate, validate_switches


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--apple-tv", required=True)
    parser.add_argument("--host", type=ipaddress.IPv4Address, required=True)
    parser.add_argument("--switches", type=int, default=100)
    args = parser.parse_args()
    if args.host.is_unspecified or args.host.is_multicast or not args.host.is_private:
        parser.error("Choose a local interface reachable from the TV")
    if not (root / "Demo/Media/tff.ts").exists():
        subprocess.run([root / "Scripts/fixtures.sh"], check=True)
    failed = []
    with controls(str(args.host)) as suite, tempfile.TemporaryDirectory() as folder:
        path = Path(folder) / "suite.json"
        path.write_text(json.dumps(suite))
        def execute(*options):
            output = subprocess.check_output([sys.executable, root / "Scripts/benchmark.py", path,
                "--apple-tv", args.apple_tv, "--gap", "0", "--fandir-only", *options], text=True)
            print(output, flush=True)
            return list(map(json.loads, Path(output.splitlines()[0]).read_text().splitlines()))
        for row in execute("--watch", "4"):
            try:
                validate(row)
            except ValueError as error:
                failed.append(f"{row['id']} {error}")
        if args.switches:
            switch, = execute("--switches", str(args.switches), "--watch", "0.35", "--ids", "h264", "hevc")
            validate_switches(switch, args.switches)
            print(f"{args.switches} changes, median {statistics.median(switch['switchMs'])} ms")
    if failed:
        sys.exit("\n".join(failed))


if __name__ == "__main__":
    main()
