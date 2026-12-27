#!/usr/bin/env python3
"""Turn local Benchmark Lab records into a standalone comparison."""
import argparse
import datetime as dt
from collections import defaultdict
from html import escape
from itertools import combinations
import json
from pathlib import Path
from statistics import median
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from Benchmark.dashboard import resource_comparison, telemetry, validation

ENGINES = {"fandir": "FandirPlayer", "vlc": "VLC", "avplayer": "AVPlayer"}


def category(row):
    return {"mpegTransportStream": "IPTV · TS", "hls": "IPTV · HLS",
            "mkv": "Emby · MKV", "mp4": "Emby · MP4"}.get(row["format"].split()[0], "Other")


def summarize(rows):
    played = [r for r in rows if r["status"] == "played"]
    summary = f"{len(played)}/{len(rows)}"
    if played:
        summary += f" · {median(r['pictureMs'] for r in played):,.0f} ms"
    return summary


def source_key(row):
    return row["id"], row["name"], row["format"], row["round"]


def environment(row):
    return row.get("device", "simulator"), row["tvOS"], row["watch"], row["timeout"]


def build_comparison(runs, baseline):
    by_source = defaultdict(list)
    seen = set()
    revisions = {r["revision"] for r in baseline}
    if not baseline or len(revisions) != 1:
        raise ValueError("Expected one baseline build")
    for old in baseline:
        key = source_key(old)
        if old["engine"] != "fandir" or key in seen or key not in runs:
            raise ValueError("Baseline needs one FandirPlayer result per matching source and round")
        new = runs[key]["fandir"]
        if (environment(old) != environment(new) or old.get("gap") != new.get("gap")
                or old.get("startAt") != new.get("startAt")
                or bool(old.get("pixelCheck")) != bool(new.get("pixelCheck"))):
            raise ValueError("Baseline and current trial settings differ")
        seen.add(key)
        by_source[key[:3]].append((old, new))

    def line(label, pairs):
        before, after = zip(*pairs)
        shared = [(a["pictureMs"], b["pictureMs"]) for a, b in pairs
                  if a["status"] == b["status"] == "played"]
        timing = "No shared starts"
        if shared:
            a, b = map(median, zip(*shared))
            change = f"{(b-a)*100/a:+.1f}%" if a else "—"
            timing = f"{a:,.0f} → {b:,.0f} ms<small>{change} · {len(shared)} shared</small>"
        return (f"<tr><td>{label}</td><td>{summarize(before)}</td>"
                f"<td>{summarize(after)}</td><td>{timing}</td></tr>")

    body = "".join(line(escape(k[1]), v) for k, v in by_source.items())
    pairs = [p for group in by_source.values() for p in group]
    body += line("<b>All baseline inputs</b>", pairs)
    return f"""<h2>FandirPlayer before and after</h2>
<p>Earlier revision {escape(revisions.pop())} ran on the same device model and tvOS version.
Each build shows successes and median first picture among successes. The last column compares
medians only where both builds played the same input and round. A negative change means a shorter wait.
Live content and network conditions varied between runs.</p>
<aside><table><thead><tr><th>Input</th><th>Earlier</th><th>Current</th><th>Shared starts</th></tr></thead>
{body}</table></aside>{resource_comparison(pairs)}"""


def controls_panel(rows, current):
    if {r["id"] for r in rows} != {"gap-1s", "gap-4s"} or len(rows) != 2:
        raise ValueError("Expected a short and long delivery gap")
    body = ""
    for r in sorted(rows, key=lambda x: x["id"]):
        if (environment(r) != environment(current) or r["revision"] != current["revision"]
                or r["engine"] != "fandir"):
            raise ValueError("Controls and player build differ")
        body += (f'<tr><td>{escape(r["id"][4:])} interruption</td><td>{int(r["rebuffers"])}</td>'
                 f'<td>{int(r["longestClockGapMs"]):,} ms</td>'
                 f'<td>{int(r["lastVideoMs"]):,} / {int(r["lastClockMs"]):,} ms'
                 f'<small>Observed {int(r["observedMs"]):,} ms</small></td></tr>')
    return f"""<h2>Controlled delivery gaps</h2>
<p>Two extra FandirPlayer trials used a generated H.264 and AAC stream. The server paused delivery
after two seconds of media. A long clock hold counts as a stall under the usual rule.
The final column shows the last observed video and clock signals. A fresh buffer can contain a repeated image.</p>
<aside><table><thead><tr><th>Network</th><th>Rebuffers</th><th>Longest clock gap</th>
<th>Last video / clock</th></tr></thead>{body}</table></aside>"""


def report(rows, day="", baseline=None, controls=None, reliability=None):
    if not rows:
        raise ValueError("No trials")
    groups, runs = defaultdict(list), defaultdict(dict)
    for row in rows:
        groups[category(row)].append(row)
        name = source_key(row)
        if row["engine"] in runs[name]:
            raise ValueError("Duplicate engine for the same source and round")
        runs[name][row["engine"]] = row
    if any(set(trials) != set(ENGINES) for trials in runs.values()):
        raise ValueError("Incomplete comparison. Expected all three engines for each input.")
    settings = {(*environment(r), r["revision"]) for r in rows}
    if len(settings) != 1:
        raise ValueError("Run settings differ. Generate separate reports.")
    device, version, watch, timeout, revision = settings.pop()
    comparison = build_comparison(runs, baseline) if baseline is not None else ""
    outages = controls_panel(controls, rows[0]) if controls is not None else ""
    def header(title):
        return "<thead><tr><th>" + title + "</th>" + "".join(
            f"<th>{e}</th>" for e in ENGINES.values()) + "</tr></thead>"
    first = {}
    for identifier, name, fmt, n in runs:
        k = (identifier, name, fmt)
        first[k] = min(first.get(k, n), n)
    overview = ""
    for key, group in groups.items():
        overview += f"<tr><td>{escape(key)}</td>"
        for engine in ENGINES:
            sample = [r for r in group if r["engine"] == engine]
            initial = [r for r in sample if r["round"] == first[source_key(r)[:3]]]
            extra = ""
            if len(initial) != len(sample):
                extra = f"<small>All rounds {summarize(sample)}</small>"
            overview += "<td>" + summarize(initial) + extra + "</td>"
        overview += "</tr>"
    paired = ""
    for key in groups:
        for a, b in combinations(ENGINES, 2):
            matches = [trial for trial in runs.values() if category(trial[a]) == key
                       and trial[a]["status"] == trial[b]["status"] == "played"]
            if not matches:
                continue
            def times(engine):
                return [trial[engine]["pictureMs"] for trial in matches]
            def confirmed(engine):
                return median(max(t[engine]["clockMs"], t[engine]["motionMs"]) for t in matches)
            va, vb = times(a), times(b)
            earlier = sum(x < y for x, y in zip(va, vb))
            paired += (f"<tr><td>{escape(key)}<small>{len(matches)} matched trials</small></td>"
                       f"<td>{ENGINES[a]} · {median(va):,.0f} ms<small>Confirmed {confirmed(a):,.0f} ms</small></td>"
                       f"<td>{ENGINES[b]} · {median(vb):,.0f} ms<small>Confirmed {confirmed(b):,.0f} ms</small></td>"
                       f"<td>{earlier} of {len(matches)}</td></tr>")
    if paired:
        paired = ('<h2>Matched starts</h2><p>This table includes repeat trials. It compares median first picture signals for the same source and round, '
                  'using only trials both players completed. Confirmation requires motion and clock progress. The last column counts earlier first pictures for player A.</p>'
                  '<aside><table><thead><tr><th>Source</th><th>Player A</th><th>Player B</th>'
                  '<th>A earlier</th></tr></thead>' + paired + '</table></aside>')
    repeat = ""
    for identifier, name, fmt in first:
        group = [r for r in rows if (r["id"], r["name"], r["format"]) == (identifier, name, fmt)]
        if len(group) <= len(ENGINES):
            continue
        repeat += f"<tr><td>{escape(name)}<small>{escape(identifier)}</small></td>"
        for engine in ENGINES:
            sample = [r for r in group if r["engine"] == engine]
            times = [r["pictureMs"] for r in sample if r["status"] == "played"]
            slow = f"<small>Slowest success {max(times):,} ms</small>" if len(times) > 1 else ""
            repeat += "<td>" + summarize(sample) + slow + "</td>"
        repeat += "</tr>"
    if repeat:
        repeat = ('<h2>Repeat reliability</h2><p>All rounds for the inputs selected for repeat testing, '
                  'including failed starts. Timings are medians of successful starts only.</p>'
                  '<aside><table>' + header("Input") + repeat + '</table></aside>')
    body = ""
    multi = any(r["round"] != 1 for r in rows)
    for (identifier, name, fmt, n), trials in runs.items():
        group = category(next(iter(trials.values())))
        label = {"mpegTransportStream": "MPEG-TS", "hls": "HLS"}.get(fmt, fmt)
        label += f" · Round {n}" if multi else ""
        body += (f'<tr data-group="{escape(group)}"><td><b>{escape(name)}</b>'
                 f'<small>{escape(identifier)} · {escape(label)}</small></td>')
        for engine in ENGINES:
            r = trials[engine]
            ok = r["status"] == "played"
            status = f"{r['pictureMs']:,} ms" if ok else escape(r["status"].capitalize())
            detail = escape(r.get("error", ""))
            if not ok and r.get("clockMs") and not r.get("pictureMs"):
                detail = "Clock advanced, no video signal"
            if ok:
                detail = f"Motion + clock {max(r['motionMs'], r['clockMs']):,} ms"
            body += f'<td><details><summary class="{"pass" if ok else "miss"}">{status}<small>{detail}</small></summary>'
            metrics = [("First picture", "pictureMs"), ("Second update", "motionMs"),
                       ("Clock moved", "clockMs"), ("Longest video gap", "longestVideoGapMs"),
                       ("Longest clock gap", "longestClockGapMs"), ("Observed", "observedMs")]
            for title, field in metrics:
                if r.get(field):
                    body += f"<div>{title} {int(r[field]):,} ms</div>"
            if "hardware" in r:
                body += "<div>Hardware decode " + ("yes" if r["hardware"] else "no") + "</div>"
            if r.get("deinterlacing"):
                body += "<div>Field deinterlacing active</div>"
            if "rebuffers" in r:
                body += f"<div>Rebuffers {int(r['rebuffers'])}</div>"
            for key, label in (("pcmFrames", "PCM sample frames"), ("maxAudioGapMs", "Largest PCM timestamp gap (ms)"),
                               ("peakQueueBytes", "Peak queue (bytes)"), ("lateFrames", "Dropped late pictures"),
                               ("decodeMs", "Decoder time (ms)"), ("retries", "Retries"), ("peakRSSMiB", "Peak RSS (MiB)")):
                if key in r:
                    body += f"<div>{label} {int(r[key]):,}</div>"
            body += "</details></td>"
        body += "</tr>"
    buttons = "".join(f'<option>{escape(key)}</option>' for key in groups)
    return f"""<!doctype html><html lang="en"><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>FandirPlayer · Benchmark Lab</title>
<style>
*{{box-sizing:border-box}}body{{background:#0b141a;color:#ecf5f6;font:16px/1.5 system-ui;margin:0}}
main{{margin:auto;max-width:1180px;padding:4vw}}h1{{font-size:clamp(2rem,4vw,3.8rem);letter-spacing:-.05em;margin:8px 0}}
h2{{margin:35px 0 4px;letter-spacing:-.025em}}p,small,details div{{color:#acc1ca}}
p{{max-width:86ch;margin:5px 0 16px}}small,details div{{font-size:13px;display:block;font-weight:400}}
aside{{overflow:auto}}table{{width:100%;border-collapse:collapse;min-width:760px;text-align:left;background:#11212a;border-radius:12px;overflow:hidden}}
th,td{{padding:14px 16px;border-bottom:1px solid #253943;width:23%;vertical-align:top;font-variant-numeric:tabular-nums}}
th{{background:#1b303a}}th:first-child,td:first-child{{width:31%}}summary{{cursor:pointer;font-weight:650}}
.pass,header{{color:#75ebce}}.miss{{color:#ffbf88}}header{{letter-spacing:.13em;font-weight:700;font-size:13px}}
select{{float:right;background:#203742;color:white;font:inherit;border:1px solid #36535b;padding:5px;border-radius:6px}}
details div{{margin:5px 0}}tr:hover{{background:#172d36}}
</style><main><header>FANDIRPLAYER &nbsp; / &nbsp; BENCHMARK LAB 2.0</header>
<h1>Playback comparison</h1>
<p>{escape(day) + " · " if day else ""}{escape(device)} · tvOS {escape(version)} · Release · {len(first)} inputs · {len(rows)} trials · Player revision {escape(revision)}</p>
<h2>Playback by format</h2>
<p>The first line counts one attempt per input. The second includes repeat trials where available. Cells show successes out of attempts and the median first picture signal among successes.
Compare timing on the same inputs below. The engines expose different signals.</p>
<aside><table>{header("Source")}{overview}</table></aside>
{comparison}
{outages}
{paired}
{repeat}
{telemetry(rows)}
{validation(reliability, rows[0])}
<h2><select aria-label="Filter trials" onchange="for (let row of document.querySelectorAll('[data-group]')) row.hidden=this.selectedIndex>0 && row.dataset.group!==this.value">
<option>All formats</option>{buttons}</select>Individual trials</h2>
<p>Expand a result for timing details. All times start when the app begins loading the source.</p>
<aside><table>{header("Input")}{body}</table></aside>
<h2>How to read these results</h2>
<p>Each engine opened the same original URL in its own app process. The order rotated by input.
Success required two video signals and an advancing clock within {timeout:g} seconds, followed by {watch:g} seconds of observation.
A gap of at least 1.5 seconds in either signal counts as a stall. A failed trial can still have shown a picture.</p>
<p>The lab polls every 50 ms. FandirPlayer reports displayed buffers that can repeat the same image, AVPlayer reports video output buffers,
and VLC reports a cumulative picture counter that can update in batches. This can delay VLC timing.
AVPlayer buffers can arrive ahead of presentation. When the clock advances without a video signal,
the lab cannot confirm what appeared on the TV. The lab checks muted video playback and clock progress. Audible sound, lip sync and long sessions need separate tests.</p>
</main></html>"""


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("logs", nargs="+", type=Path)
    parser.add_argument("-o", type=Path, required=True)
    parser.add_argument("--baseline", type=Path, help="FandirPlayer-only trials from a previous build")
    parser.add_argument("--controls", type=Path, nargs=2, help="Short and long outage results")
    parser.add_argument("--reliability", nargs="+", type=Path, help="Separate fault, switch or soak logs")
    args = parser.parse_args()
    def read(paths):
        return [json.loads(line) for path in paths for line in path.read_text().splitlines()]
    data = read(args.logs)
    baseline = read([args.baseline]) if args.baseline else None
    controls = read(args.controls) if args.controls else None
    dates = set()
    for path in args.logs:
        try:
            dates.add(dt.datetime.strptime(path.stem, "%Y%m%dT%H%M%SZ").date().isoformat())
        except ValueError:
            pass
    day = dates.pop() + " UTC" if len(dates) == 1 else ""
    args.o.write_text(report(data, day, baseline, controls, read(args.reliability or [])), encoding="utf-8")
