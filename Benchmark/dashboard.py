"""Render redacted, independently versioned validation rows beside comparison trials."""
from html import escape
from statistics import median


def telemetry(rows):
    if not any(row.get("schema") == 2 for row in rows):
        return ""
    body = ""
    for engine in ("fandir", "vlc", "avplayer"):
        sample = [r for r in rows if r["engine"] == engine and r["status"] == "played"
                  and r.get("schema") == 2]
        if not sample:
            continue
        def mid(field):
            values = [float(r[field]) for r in sample if r.get(field) is not None]
            return f"{median(values):.1f}" if values else "—"
        body += (f'<tr><td>{engine}</td><td>{len(sample)}</td><td>{mid("cpuPercent")}%</td>'
                 f'<td>{mid("peakRSSMiB")} MiB</td><td>{mid("longestVideoGapMs")} ms</td></tr>')
    return f"""<h2>Resources during successful starts</h2>
<p>Each figure is a median across successful trials for that player. The mix of formats varies by engine.
CPU includes the benchmark process and 100% corresponds to one core. Memory is the sampled peak resident set.
A gap measures time between probe signals and can include batched counter updates.</p>
<aside><table><thead><tr><th>Player</th><th>Trials</th><th>CPU</th><th>Peak memory</th>
<th>Longest video gap</th></tr></thead>{body}</table></aside>"""


def validation(rows, current):
    if not rows:
        return ""
    body = ""
    for row in rows:
        if (row.get("schema") != 2 or row["engine"] != "fandir" or
            (row["device"], row["tvOS"]) != (current["device"], current["tvOS"])):
            raise ValueError("Validation requires same-device Benchmark Lab 2 FandirPlayer results")
        label = escape(row["name"])
        seconds = row["observedMs"] / 1000
        detail = f'{seconds:,.1f} s · {escape(row["revision"])}'
        if row.get("startAt"):
            detail += f' · seek to {row["startAt"]:g} s'
        status = escape(row["status"])
        if "switchMs" in row:
            good = sorted(v for v in row["switchMs"] if v > 0)
            evidence = f'{len(good)}/{len(row["switchMs"])} changes'
            if good:
                evidence += f'<small>Median {median(good):,.0f} ms · p95 {good[(95*len(good)-1)//100]:,} ms</small>'
        else:
            evidence = (f'{row["longestVideoGapMs"]:,} ms max video gap'
                        f'<small>{row.get("rebuffers", 0)} holds · {row.get("retries", 0)} reconnects · '
                        f'{row.get("jumps", 0)} timestamp repairs · {row.get("corruptPackets", 0)} discarded</small>')
            if row.get("pixelCheck"):
                evidence += '<small>Pixel changes sampled</small>'
                if "gapMediaStartMs" in row:
                    evidence += (f'<small>At {row["gapMediaStartMs"]/1000:.2f}–{row["gapMediaEndMs"]/1000:.2f} s '
                                 f'· {row["gapEnqueuedFrames"]:,} pictures enqueued · '
                                 f'{row["gapSurfaceChanges"]:,} surface changes</small>')
        body += (f'<tr><td>{label}<small>{detail}</small></td><td>{status}</td><td>{evidence}</td>'
                 f'<td>{row["peakRSSMiB"]} MiB<small>{row.get("cpuPercent", 0):.1f}% CPU</small></td></tr>')
        checkpoints = row.get("checkpoints", [])
        if checkpoints:
            updates = "Switches" if "switchMs" in row else "Picture updates"
            samples = "".join(f'<tr><td>{v["elapsedMs"]/1000:,.1f}</td><td>{v["rssMiB"]}</td>'
                              f'<td>{v["updates"]:,}</td><td>{v["cpuPercent"]:.1f}%</td></tr>' for v in checkpoints)
            body += (f'<tr><td colspan="4"><details><summary>{len(checkpoints)} checkpoints</summary>'
                     f'<table><thead><tr><th>Elapsed (s)</th><th>RSS (MiB)</th><th>{updates}</th>'
                     f'<th>CPU</th></tr></thead>{samples}</table></details></td></tr>')
    return f"""<h2>Separate reliability runs</h2>
<p>Build and duration appear under each input. These runs are excluded from the three-player timings.
A forced pause can count as a stall even when playback recovers. Pixel checks can flag real still scenes.
The switch test keeps the process alive and measures teardown through first picture.</p>
<aside><table><thead><tr><th>Input</th><th>Observation</th><th>Evidence</th><th>Peak memory</th></tr></thead>
{body}</table></aside>"""


def resource_comparison(pairs):
    """Compare only successful, equivalent trials with complete process telemetry."""
    groups = {}
    required = ("cpuPercent", "peakRSSMiB", "decodeMs", "decodedVideo", "hardware", "deinterlacing")

    def path(row):
        if row["deinterlacing"]:
            return "Fields"
        return "Hardware" if row["hardware"] else "Software"

    for previous, current in pairs:
        if not all(r.get("schema") == 2 and r["status"] == "played"
                   and all(r.get(k) is not None for k in required) and r["decodedVideo"] > 0
                   for r in (previous, current)):
            continue
        if path(previous) != path(current):
            continue
        key = previous["format"].split()[0], path(previous)
        groups.setdefault(key, []).append((previous, current))
    if not groups:
        return ""

    def metric(group, value, digits, unit):
        old, new = (median(value(r) for r in part) for part in zip(*group))
        return f"<td>{old:.{digits}f} → {new:.{digits}f} {unit}</td>"

    body = ""
    for (fmt, decoder), group in sorted(groups.items()):
        label = "TS" if fmt == "mpegTransportStream" else fmt.upper()
        body += (f'<tr><td>{escape(label)} · {decoder}<small>{len(group)} matched</small></td>'
                 + metric(group, lambda r: r["cpuPercent"], 1, "%")
                 + metric(group, lambda r: r["peakRSSMiB"], 1, "MiB")
                 + metric(group, lambda r: r["decodeMs"] / r["decodedVideo"], 2, "ms")
                 + "</tr>")
    return f"""<h2>FandirPlayer resource use</h2>
<p>Earlier → current medians for identical inputs and rounds completed on the same decoder path.
CPU includes the benchmark process. One core at full use is 100%. The last column divides elapsed
decoder time by decoded pictures for each trial. Short runs include startup overhead.</p>
<aside><table><thead><tr><th>Path</th><th>CPU</th><th>Peak memory</th><th>Decoder time per picture</th></tr></thead>
{body}</table></aside>"""
