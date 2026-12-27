"""Physical Apple TV transport. Only the redacted result crosses stdout."""
import base64
import json
import re
from pathlib import Path
import subprocess
import tempfile


def ctl(*args, timeout=30):
    p = subprocess.run(["xcrun", "devicectl", *args], capture_output=True, timeout=timeout)
    if p.returncode:
        raise RuntimeError(f"Device operation {args[1]} failed ({p.returncode})")
    return p.stdout


def identify(device):
    with tempfile.TemporaryDirectory() as d:
        path = Path(d) / "device.json"
        ctl("device", "info", "details", "--device", device, "--json-output", str(path))
        data = json.loads(path.read_text())["result"]
        return data["hardwareProperties"]["productType"], data["deviceProperties"]["osVersionNumber"]


def decode_result(log):
    # FFmpeg can leave a terminal color reset on the same line as the payload.
    # Accept only ANSI reset codes before our marker, never arbitrary log text.
    for line in log.splitlines():
        match = re.fullmatch(rb"(?:\x1b\[[0-9;]*m)*FPRESULT:([A-Za-z0-9+/=]+)", line)
        if match:
            return json.loads(base64.b64decode(match[1], validate=True))
    raise RuntimeError("The benchmark exited without a result")


def trial_request(source, engine, args):
    return dict(engine=engine, url=source["url"], live=source.get("isLive", False),
                verifyMotion=source.get("verifyMotion", False), finite=source.get("finite", False),
                timeout=args.timeout, watch=args.watch, switches=source.get("switches"),
                channels=source.get("channels"), startAt=source.get("startAt"))


def run_tv(device, bundle, source, engine, args):
    with tempfile.TemporaryDirectory() as d:
        path = Path(d) / "trial.json"
        path.write_text(json.dumps(trial_request(source, engine, args)))
        ctl("device", "copy", "to", "--device", device, "--source", str(path),
            "--domain-type", "appDataContainer", "--domain-identifier", bundle,
            "--destination", "tmp/trial.json")
    try:
        log = ctl("device", "process", "launch", "--device", device,
                  "--terminate-existing", "--console", bundle, "--device-trial",
                  timeout=(args.timeout + args.watch + 2) * (1 + source.get("switches", 0)) + 20)
        return decode_result(log)
    except subprocess.TimeoutExpired:
        pass
    raise RuntimeError("Device did not return a result. Check app launch, permissions and device connection.")
