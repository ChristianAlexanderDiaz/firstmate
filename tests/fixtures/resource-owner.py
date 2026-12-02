#!/usr/bin/env python3
"""Fixture only: fresh synthetic dotfiles monitor and controllable policy clock.

The production owner and every real client/socket path remain intact.
An optional process-table.json supplies synthetic process identities; otherwise
an orphan-controller marker reports one live process as parented by process 1.
An optional legacy-owner marker models an owner that predates
portable status and browser bridge recovery.
No thermal load, machine settings, user daemon or runtime backend is involved.
"""
import importlib.util
import json
import os
import signal
from pathlib import Path
import sys
import threading
import time
import types

if sys.argv[1] == "--pmset":
    fixture = json.loads(Path(sys.argv[2]).read_text())
    print(fixture.get("output", ""))
    sys.exit(fixture.get("returncode", 0))

sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("resource", sys.argv[1])
resource = importlib.util.module_from_spec(spec)
spec.loader.exec_module(resource)
root = Path(sys.argv[2])
real_thermal_sleep_log = resource.thermal_sleep_log


def thermal_sleep_log(since, until):
    fixture = root / "pmset.json"
    if fixture.exists():
        return real_thermal_sleep_log(since, until,
            command=[sys.executable, __file__, "--pmset", str(fixture)], platform="darwin")
    # Never read the host power log, even when this fixture runs on a Mac.
    return {"state": "unsupported"}


resource.thermal_sleep_log = thermal_sleep_log
real_init = resource.Budget.__init__


def init(budget, config, digest):
    real_init(budget, config, digest, power_log_reader=thermal_sleep_log)


resource.Budget.__init__ = init
real_time = time
real_uptime = resource.uptime
real_process_table = resource.process_table
wall_epoch = real_time.time() - real_time.monotonic()


def wall_time():
    # Keep the synthetic monitor and owner on one stable wall-clock basis.
    # Host clock corrections must not restart this fixture's policy recovery.
    return wall_epoch + real_time.monotonic()


def process_table(pids=None):
    fake = root / "process-table.json"
    if fake.exists():
        return {int(pid): row for pid, row in json.loads(fake.read_text()).items()
                if pids is None or int(pid) in pids}
    rows = real_process_table(pids)
    try:
        orphan = int((root / "orphan-controller").read_text())
        if orphan in rows:
            rows[orphan]["ppid"] = 1
    except (OSError, ValueError):
        pass
    return rows


resource.process_table = process_table
resource.host_capacity = lambda: {"memoryMiB": 32768, "cores": 15, "load1": 0}
real_linux_headroom = resource.linux_headroom
if (root / "proc").exists():
    def fixture_linux_headroom():
        sample = real_linux_headroom(root / "proc")
        sample["host"]["cores"] = 15
        return sample
    resource.linux_headroom = fixture_linux_headroom
real_execve = os.execve


def execve(executable, argv, env):
    # Preserve synthetic telemetry/time across a real exec handoff. Socket and
    # lock descriptors, the production serve loop and ledger remain real.
    real_execve(executable, [executable, __file__, argv[1], str(root)], env)


resource.os.execve = execve
real_handle = resource.Budget.handle


def handle(budget, request):
    if (root / "legacy-upgrade").exists():
        if request.get("op") == "upgrade":
            raise resource.Refusal("unknown request operation")
        request.pop("restartProtocol", None)
    legacy = (root / "legacy-owner").exists() and isinstance(request, dict)
    if legacy and request.get("op") == "inherit-browser":
        raise resource.Refusal("invalid request nonce")
    result = real_handle(budget, request)
    drop = root / "drop-response"
    if drop.exists() and drop.read_text() == request.get("op"):
        drop.unlink()
        os.kill(os.getpid(), signal.SIGKILL)
    # Delay one acknowledgement after the real mutation, like an overloaded
    # single owner. Delay alone must not replay a bind or cancel live work.
    delay = root / "delay-response"
    if delay.exists() and delay.read_text() == request.get("op"):
        delay.unlink()
        (root / "response-waiting").write_text(request["op"])
        while not (root / "release-response").exists():
            time.sleep(0.05)
    if legacy:
        result.pop("cpuWorkers", None)
    if legacy and request.get("op") == "status":
        result.pop("portable", None)
    return result


resource.Budget.handle = handle


def awake_uptime():
    try:
        slept = float((root / "sleep-offset").read_text())
    except (OSError, ValueError):
        slept = 0
    return real_uptime() - slept


resource.uptime = awake_uptime


def offset():
    try:
        return float((root / "clock").read_text())
    except (OSError, ValueError):
        return 0


resource.time = types.SimpleNamespace(time=wall_time, monotonic=lambda: real_time.monotonic() + offset(),
                                      sleep=real_time.sleep, strftime=real_time.strftime, gmtime=real_time.gmtime)


def publish():
    while True:
        try:
            sample = json.loads((root / "input.json").read_text())
            if sample.pop("_missing", False):
                (root / "monitor.json").unlink(missing_ok=True)
            elif sample.pop("_malformed", False):
                (root / "monitor.json").write_text("{")
            else:
                sample.setdefault("bootSessionUUID", resource.boot_id())
                sample.setdefault("timestamp", wall_time())
                sample.setdefault("uptimeSeconds", resource.uptime())
                sample.setdefault("sequence", int(real_time.monotonic() * 100))
                target = root / "monitor.tmp"
                target.write_text(json.dumps(sample))
                os.replace(target, root / "monitor.json")
        except (OSError, ValueError):
            pass
        real_time.sleep(0.05)


threading.Thread(target=publish, daemon=True).start()
name, config, digest = resource.load_config(str(root / "config.json"))
resource.serve(config, digest)
