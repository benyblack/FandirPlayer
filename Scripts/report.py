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


def report(rows, day=""):
    if not rows:
        raise ValueError("No trials")
    groups, runs = defaultdict(list), defaultdict(dict)
    for row in rows:
        groups[category(row)].append(row)
        name = (row["id"], row["name"], row["format"], row["round"])
        if row["engine"] in runs[name]:
            raise ValueError("Duplicate engine for the same source and round")
        runs[name][row["engine"]] = row
    if any(set(trials) != set(ENGINES) for trials in runs.values()):
        raise ValueError("Incomplete comparison. Expected all three engines for each input.")
    settings = {(r.get("device", "simulator"), r["tvOS"], r["revision"], r["watch"], r["timeout"]) for r in rows}
    if len(settings) != 1:
        raise ValueError("Run settings differ. Generate separate reports.")
    device, version, revision, watch, timeout = settings.pop()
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
            sample = [r for r in group if r["engine"] == engine and
                      r["round"] == first[(r["id"], r["name"], r["format"])]]
            overview += "<td>" + summarize(sample) + "</td>"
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
            va, vb = times(a), times(b)
            earlier = sum(x < y for x, y in zip(va, vb))
            paired += (f"<tr><td>{escape(key)}<small>{len(matches)} matched trials</small></td>"
                       f"<td>{ENGINES[a]} · {median(va):,.0f} ms</td>"
                       f"<td>{ENGINES[b]} · {median(vb):,.0f} ms</td>"
                       f"<td>{earlier} of {len(matches)}</td></tr>")
    if paired:
        paired = ('<h2>Matched starts</h2><p>This table includes repeat trials. It compares median first picture signals for the same source and round, '
                  'using only trials both players completed. The last column counts earlier signals for player A.</p>'
                  '<aside><table><thead><tr><th>Source</th><th>Player A</th><th>Player B</th>'
                  '<th>A earlier</th></tr></thead>' + paired + '</table></aside>')
    repeat = ""
    for identifier, name, fmt in first:
        group = [r for r in rows if (r["id"], r["name"], r["format"]) == (identifier, name, fmt)]
        if len(group) <= len(ENGINES):
            continue
        repeat += f"<tr><td>{escape(name)}<small>{escape(identifier)}</small></td>"
        for engine in ENGINES:
            repeat += "<td>" + summarize([r for r in group if r["engine"] == engine]) + "</td>"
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
</style><main><header>FANDIRPLAYER &nbsp; / &nbsp; BENCHMARK LAB</header>
<h1>Playback comparison</h1>
<p>{escape(day) + " · " if day else ""}{escape(device)} · tvOS {escape(version)} · Release · {len(first)} inputs · {len(rows)} trials · Player revision {escape(revision)}</p>
<h2>First attempt by format</h2>
<p>Each input counts once per engine. Cells show successes out of attempts and the median first picture signal among successes.
Compare timing on the same inputs below. The engines expose different signals.</p>
<aside><table>{header("Source")}{overview}</table></aside>
{paired}
{repeat}
<h2><select aria-label="Filter trials" onchange="for (let row of document.querySelectorAll('[data-group]')) row.hidden=this.selectedIndex>0 && row.dataset.group!==this.value">
<option>All formats</option>{buttons}</select>Individual trials</h2>
<p>Expand a result for timing details. All times start when the app begins loading the source.</p>
<aside><table>{header("Input")}{body}</table></aside>
<h2>How to read these results</h2>
<p>Each engine opened the same original URL in its own app process. The order rotated by input.
Success required two video updates and an advancing clock within {timeout:g} seconds, followed by {watch:g} seconds of observation.
A gap of at least 1.5 seconds in either signal counts as a stall. A failed trial can still have shown a picture.</p>
<p>The lab polls every 50 ms. FandirPlayer reports displayed buffers, AVPlayer reports video output buffers,
and VLC reports a cumulative picture counter that can update in batches. This can delay VLC timing.
AVPlayer buffers can arrive ahead of presentation. The lab checks muted video playback and clock progress. Audible sound, lip sync and long sessions need separate tests.</p>
</main></html>"""


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("logs", nargs="+", type=Path)
    parser.add_argument("-o", type=Path, required=True)
    args = parser.parse_args()
    data = [json.loads(line) for path in args.logs for line in path.read_text().splitlines()]
    dates = set()
    for path in args.logs:
        try:
            dates.add(dt.datetime.strptime(path.stem, "%Y%m%dT%H%M%SZ").date().isoformat())
        except ValueError:
            pass
    day = dates.pop() + " UTC" if len(dates) == 1 else ""
    args.o.write_text(report(data, day), encoding="utf-8")
