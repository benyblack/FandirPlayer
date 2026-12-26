"""Physical Apple TV transport. Only the redacted result crosses stdout."""
import base64
import json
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


def run_tv(device, bundle, source, engine, args):
    with tempfile.TemporaryDirectory() as d:
        path = Path(d) / "trial.json"
        path.write_text(json.dumps(dict(engine=engine, url=source["url"], live=source.get("isLive", False),
                                        timeout=args.timeout, watch=args.watch)))
        ctl("device", "copy", "to", "--device", device, "--source", str(path),
            "--domain-type", "appDataContainer", "--domain-identifier", bundle,
            "--destination", "tmp/trial.json")
    try:
        log = ctl("device", "process", "launch", "--device", device,
                  "--terminate-existing", "--console", bundle, "--device-trial",
                  timeout=args.timeout + args.watch + 20)
        for line in log.splitlines():
            if line.startswith(b"FPRESULT:"):
                return json.loads(base64.b64decode(line.split(b":", 1)[1]))
    except subprocess.TimeoutExpired:
        pass
    raise RuntimeError("Device did not return a result. Check app launch, permissions and device connection.")
