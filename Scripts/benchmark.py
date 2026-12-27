#!/usr/bin/env python3
"""Run the tvOS benchmark in isolated processes, without putting URLs on command lines."""
import argparse
import datetime as dt
import json
import fcntl
import math
import os
from pathlib import Path
import subprocess
import sys
import time
from urllib.parse import urlparse

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
from Benchmark.emby import movies
from Benchmark.device import identify, run_tv, trial_request

LAB = ROOT / ".build/benchmark"
BUNDLE = "dev.fandir.player.benchmark"
ENGINES = ["fandir", "vlc", "avplayer"]


def sim(*args, check=True, timeout=30):
    p = subprocess.run(["xcrun", "simctl", *args], capture_output=True, timeout=timeout)
    if check and p.returncode:
        raise SystemExit(f"Simulator {args[0]} failed. Check the device ID and build.")
    return p.stdout.decode().strip()


def run(device, cache, source, engine, args):
    request = cache / "trial.json"
    result = cache / "result.json"
    temp = cache / "trial.tmp"
    result.unlink(missing_ok=True)
    try:
        temp.write_text(json.dumps(trial_request(source, engine, args)))
        temp.replace(request)
        sim("launch", "--terminate-running-process", device, BUNDLE)
        until = time.monotonic() + (args.timeout + args.watch + 2) * (1 + source.get("switches", 0)) + 6
        while time.monotonic() < until:
            if result.exists():
                return json.loads(result.read_text())
            time.sleep(.15)
        return {"status": "no-result", "error": "process exit or watchdog"}
    finally:
        try:
            sim("terminate", device, BUNDLE, check=False)
        finally:
            for f in (request, result, temp):
                f.unlink(missing_ok=True)


def schedule(sources, rounds, first=1, offset=0):
    for r in range(first - 1, first - 1 + rounds):
        for index, src in enumerate(sources):
            for i in range(len(ENGINES)):
                yield r + 1, src, ENGINES[(i + index + r + offset) % len(ENGINES)]


def main():
    os.umask(0o077)
    ap = argparse.ArgumentParser()
    ap.add_argument("--emby", help="Emby API root")
    ap.add_argument("--key-file", type=Path, default=ROOT / ".build/emby-key")
    ap.add_argument("--movie", action="append", help="Exact name@container, repeatable")
    ap.add_argument("suite", type=Path, nargs="?", help="Local JSON array of id, description, kindHint and url")
    ap.add_argument("--ids", nargs="+")
    ap.add_argument("--fandir-only", action="store_true", help="Record a FandirPlayer baseline or control")
    devices = ap.add_mutually_exclusive_group()
    devices.add_argument("--apple-tv", help="Physical device ID with the signed benchmark app installed")
    devices.add_argument("--device", help="Dedicated tvOS simulator UDID")
    ap.add_argument("--order-offset", type=int, default=0, help="Original zero-based position of a contiguous subset")
    ap.add_argument("--first-round", type=int, default=1)
    ap.add_argument("--rounds", type=int, default=1)
    ap.add_argument("--timeout", type=float, default=10)
    ap.add_argument("--watch", type=float, default=5)
    ap.add_argument("--gap", type=float, default=4)
    ap.add_argument("--switches", type=int, default=0, help="Fandir-only warm process channel changes")
    ap.add_argument("--motion", action="store_true", help="Sample changed pixels in FandirPlayer")
    ap.add_argument("--start-at", type=float, help="Seek to a movie position in seconds for FandirPlayer diagnosis")
    args = ap.parse_args()
    if not all(math.isfinite(x) for x in (args.timeout, args.watch, args.gap)):
        ap.error("Trial settings must be finite")
    if args.first_round < 1 or args.rounds < 1 or args.timeout < 1 or args.watch < (0.25 if args.switches else 2) or args.gap < 0:
        ap.error("Invalid trial settings")
    if bool(args.suite) == bool(args.emby):
        ap.error("Choose either a local suite or --emby")
    if args.emby:
        if not args.movie:
            ap.error("Specify --movie")
        try:
            sources = movies(args.emby, args.key_file, args.movie)
        except (OSError, ValueError, KeyError) as error:
            ap.error(f"Cannot resolve Emby movies ({type(error).__name__}). Check server, key and titles.")
    else:
        sources = json.loads(args.suite.read_text())
    by_id = {src["id"]: src for src in sources}
    if len(by_id) != len(sources) or not sources:
        ap.error("Supply distinct source IDs")
    if args.ids:
        if len(set(args.ids)) != len(args.ids) or not set(args.ids) <= by_id.keys():
            ap.error("Unknown source ID")
        sources = [by_id[i] for i in args.ids]
    for src in sources:
        labels = [src["id"], src["description"].split(" ·")[0], src["kindHint"]]
        if any(not label.strip() or "://" in label or "api_key=" in label.lower() for label in labels):
            ap.error("Provide safe source labels without URLs or keys")
        if urlparse(src["url"]).scheme not in ("http", "https"):
            ap.error("Only HTTP(S) sources are supported")
        for field in ("switches", "channels", "startAt"):
            src.pop(field, None)
        if args.start_at is not None:
            if (not args.fandir_only or src.get("isLive") or args.switches
                    or not math.isfinite(args.start_at) or not 0 < args.start_at < 1e9):
                ap.error("Use --start-at with a positive movie position and --fandir-only")
            src["startAt"] = args.start_at
        if args.motion:
            src["verifyMotion"] = True
    if args.switches:
        if not (1 <= args.switches <= 1000 and args.fandir_only and len(sources) >= 2
                and all(s.get("isLive") for s in sources)):
            ap.error("Use --fandir-only and at least two live sources with 1 to 1000 switches")
        sources = [dict(sources[0], id="switch", description="Channel switching", kindHint="switch",
                        channels=[s["url"] for s in sources], switches=args.switches)]
    LAB.mkdir(parents=True, exist_ok=True)
    lock = (LAB / "run.lock").open("a")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        ap.error("Another benchmark is running")
    if args.apple_tv:
        device = args.apple_tv
        model, version = identify(device)
    else:
        model = "simulator"
        selected = LAB / "device"
        if not args.device and not selected.exists():
            selected.write_text(sim("create", "Fandir Benchmark TV",
                                    "com.apple.CoreSimulator.SimDeviceType.Apple-TV-4K-4th-generation-1080p"))
        device = args.device or selected.read_text().strip()
        sim("bootstatus", device, "-b", timeout=180)
        app = LAB / "dd/Build/Products/Release-appletvsimulator/Benchmark.app"
        sim("install", device, str(app), timeout=90)
        cache = Path(sim("get_app_container", device, BUNDLE, "data")) / "Library/Caches"
        cache.mkdir(exist_ok=True, parents=True)
        version = sim("getenv", device, "SIMULATOR_RUNTIME_VERSION", check=False)
    stamp = dt.datetime.now(dt.timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    out = LAB / (stamp + ".jsonl")
    print(out, flush=True)
    build = subprocess.check_output(["git", "-C", str(ROOT), "rev-parse", "--short", "HEAD"], text=True).strip()
    with out.open("x") as f:
        trials = schedule(sources, args.rounds, args.first_round, args.order_offset)
        if args.fandir_only:
            trials = (t for t in trials if t[2] == "fandir")
        for index, (r, src, engine) in enumerate(trials):
            if index:
                time.sleep(args.gap)
            print(f"{r} {src['id']} {engine}", end=" ", flush=True)
            if args.apple_tv:
                row = run_tv(device, BUNDLE, src, engine, args)
            else:
                row = run(device, cache, src, engine, args)
            row.update(id=src["id"], name=src["description"].split(" ·")[0],
                       format=src["kindHint"], engine=engine, round=r, watch=args.watch,
                       timeout=args.timeout, gap=args.gap, tvOS=version, revision=row.pop("appRevision", None) or build, device=model)
            f.write(json.dumps(row, ensure_ascii=False) + "\n")
            f.flush()
            print(row["status"], row.get("pictureMs"), row.get("error", ""), flush=True)
    print("Completed", out)
    lock.close()


if __name__ == "__main__":
    main()
