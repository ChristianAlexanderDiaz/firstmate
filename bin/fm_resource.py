#!/usr/bin/env python3
"""Per-user deterministic admission owner; no model, daemon or backend lifecycle calls.

Wire/configuration owner: --help and the parser below. Snapshots use atomic
replacement; transitions append durably. The lifetime flock is never removed.
Clients cannot grant leases.
"""

import argparse
import collections
import ctypes
import datetime
import fcntl
import hashlib
import json
import math
import os
import re
from pathlib import Path
import select
import shlex
import shutil
import signal
import socket
import stat
import struct
import subprocess
import sys
import tempfile
import time
import uuid

CLASSES = {"test": 1024, "build": 3072, "browser": 2048, "graph": 512,
           "exclusive": 4096, "worker": 512}
CAPACITY_FIELDS = ("maxResidentWorkers", "memoryMiB", "maxHeavyJobs")
LEVELS = ("Stop and cancel", "Stop", "Reduced", "Normal", "Full")
SMALL_CLASSES = ("test", "graph", "browser")
# Learned per-task peaks kept per class; the least recently observed go first.
TASK_PEAK_LIMIT = 256
LARGE_CLASSES = ("build", "exclusive")
MEMORY_WARNING = "memory warning: heavy compute held"
STUCK_QUEUE_SECONDS = 10 * 60
HOLD_ALERT_SECONDS = 10 * 60
LONG_HELD_EXCLUSIVE_SECONDS = 60 * 60
POLICY_LOG_LIMIT = 64 * 1024 * 1024
POLICY_LOG_RETENTION = 48 * 60 * 60
HERE = Path(__file__).resolve().parent
BOOT = None


class Refusal(Exception):
    pass


class AdmissionWaitDisconnected(Exception):
    """Recheck admission with the same nonce after losing a notification socket."""


def boot_id():
    global BOOT
    if BOOT is None:
        if sys.platform == "darwin":
            BOOT = subprocess.check_output(["/usr/sbin/sysctl", "-n", "kern.bootsessionuuid"], text=True).strip()
        else:
            BOOT = Path("/proc/sys/kernel/random/boot_id").read_text().strip()
    return BOOT


def uptime():
    if sys.platform == "darwin":
        # Matches Foundation systemUptime, including the monitor's sleep basis.
        # CLOCK_UPTIME_RAW (8) is mach_absolute_time, like systemUptime.
        class Timespec(ctypes.Structure):
            _fields_ = [("seconds", ctypes.c_long), ("nanos", ctypes.c_long)]
        ts = Timespec()
        if ctypes.CDLL(None).clock_gettime(8, ctypes.byref(ts)) != 0:
            raise Refusal("cannot read host uptime")
        return ts.seconds + ts.nanos / 1e9
    return float(Path("/proc/uptime").read_text().split()[0])


def thermal_sleep_log(since, until, command=("/usr/bin/pmset", "-g", "log"), platform=None):
    """Read historical emergency evidence only on macOS; injectable for labs."""
    if (sys.platform if platform is None else platform) != "darwin":
        return {"state": "unsupported"}
    result = {"checkedAt": until, "since": since}
    try:
        output = subprocess.run(command, capture_output=True, text=True, timeout=3, check=True)
    except (OSError, subprocess.SubprocessError, UnicodeError) as error:
        # Do not copy arbitrary command output or local paths into status.
        return dict(result, state="unavailable", error=type(error).__name__)
    for line in output.stdout.splitlines():
        if "Thermal Emergency Sleep" not in line:
            continue
        match = re.match(r"^(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d)(?:\s*([+-]\d{4}))?", line)
        if not match:
            continue
        stamp = match[1] + (" " + match[2] if match[2] else "")
        try:
            # Older pmset output omits the offset and uses the host's local time.
            observed = datetime.datetime.strptime(stamp, "%Y-%m-%d %H:%M:%S" + (" %z" if match[2] else "")).timestamp()
        except (ValueError, OverflowError, OSError):
            continue
        if math.floor(since) <= observed <= until:
            return dict(result, state="emergency", logTimestamp=stamp, timestamp=observed)
    return dict(result, state="clear")


def process_table(pids=None):
    """Kernel-derived start identity plus pgrp; zombies do not retain a slot."""
    rows = {}
    if sys.platform != "darwin":
        directories = Path("/proc").iterdir() if pids is None else (Path("/proc") / str(pid) for pid in pids)
        for directory in directories:
            if not directory.name.isdigit():
                continue
            try:
                if directory.stat().st_uid != os.getuid():
                    continue
                raw = (directory / "stat").read_text()
                fields = raw[raw.rfind(")") + 2:].split()
                if fields[0] == "Z":
                    continue
                rows[int(directory.name)] = {"start": fields[19], "ppid": int(fields[1]),
                    "pgid": int(fields[2]), "rssKiB": int(fields[21]) * os.sysconf("SC_PAGE_SIZE") // 1024,
                    "cpuTicks": int(fields[11]) + int(fields[12]),
                    "cpuSeconds": (int(fields[11]) + int(fields[12])) / os.sysconf("SC_CLK_TCK")}
            except (OSError, ValueError, IndexError):
                continue
        return rows
    # proc_pidinfo(PROC_PIDTBSDINFO) supplies microsecond start times on macOS;
    # ps lstart only has second resolution and is insufficient for PID reuse.
    class BSDInfo(ctypes.Structure):
        _fields_ = [("flags", ctypes.c_uint32), ("status", ctypes.c_uint32),
            ("xstatus", ctypes.c_uint32), ("pid", ctypes.c_uint32),
            ("ppid", ctypes.c_uint32), ("uid", ctypes.c_uint32),
            ("gid", ctypes.c_uint32), ("ruid", ctypes.c_uint32),
            ("rgid", ctypes.c_uint32), ("svuid", ctypes.c_uint32),
            ("svgid", ctypes.c_uint32), ("rfu", ctypes.c_uint32),
            ("comm", ctypes.c_char * 16), ("name", ctypes.c_char * 32),
            ("nfiles", ctypes.c_uint32), ("pgid", ctypes.c_uint32),
            ("pjobc", ctypes.c_uint32), ("tdev", ctypes.c_uint32),
            ("tpgid", ctypes.c_uint32), ("nice", ctypes.c_int32),
            ("start_sec", ctypes.c_uint64), ("start_usec", ctypes.c_uint64)]
    lib = ctypes.CDLL("/usr/lib/libproc.dylib")
    class TaskInfo(ctypes.Structure):
        _fields_ = [(name, ctypes.c_uint64) for name in (
            "virtual", "resident", "user", "system", "threads_user", "threads_system")] + [
            (name, ctypes.c_int32) for name in ("policy", "faults", "pageins", "cow_faults",
            "messages_sent", "messages_received", "syscalls_mach", "syscalls_unix",
            "csw", "threadnum", "numrunning", "priority")]
    if pids is None:
        size = lib.proc_listpids(4, os.getuid(), None, 0)
        if size <= 0:
            raise Refusal("cannot enumerate host processes")
        # Allow growth between the sizing call and the actual read.
        buffer = (ctypes.c_int * (size // ctypes.sizeof(ctypes.c_int) + 256))()
        count = lib.proc_listpids(4, os.getuid(), buffer, ctypes.sizeof(buffer))
        if count <= 0 or count >= ctypes.sizeof(buffer):
            raise Refusal("incomplete host process enumeration")
        pids = buffer[:count // ctypes.sizeof(ctypes.c_int)]
    for pid in pids:
        info = BSDInfo()
        if lib.proc_pidinfo(pid, 3, 0, ctypes.byref(info), ctypes.sizeof(info)) != ctypes.sizeof(info):
            continue
        if info.uid != os.getuid() or info.status == 5:
            continue
        task = TaskInfo()
        measured = lib.proc_pidinfo(pid, 4, 0, ctypes.byref(task), ctypes.sizeof(task)) == ctypes.sizeof(task)
        rows[pid] = {"start": f"{info.start_sec}.{info.start_usec:06d}",
                     "ppid": info.ppid, "pgid": info.pgid,
                     "rssKiB": task.resident // 1024 if measured else 0,
                     "cpuSeconds": (task.user + task.system) / 1e9 if measured else None}
    return rows


def identity(pid, table=None):
    row = (table if table is not None else process_table([pid])).get(pid)
    if row is None:
        raise Refusal(f"process {pid} is not live")
    return {"boot": boot_id(), "pid": pid, "start": row["start"]}


def host_capacity():
    """Read host capacity without forking a telemetry subprocess."""
    if sys.platform == "darwin":
        value, size = ctypes.c_uint64(), ctypes.c_size_t(8)
        if ctypes.CDLL(None).sysctlbyname(b"hw.memsize", ctypes.byref(value), ctypes.byref(size), None, 0):
            raise Refusal("host physical memory is unavailable")
        memory = value.value / 1048576
    else:
        memory = os.sysconf("SC_PHYS_PAGES") * os.sysconf("SC_PAGE_SIZE") / 1048576
    return {"memoryMiB": memory, "cores": os.cpu_count() or 1, "load1": os.getloadavg()[0]}


def linux_headroom(proc=Path("/proc")):
    """Read admission headroom directly; no invented thermal or power data."""
    fields = {}
    for line in (proc / "meminfo").read_text().splitlines():
        key, value = line.split(":", 1)
        if key in ("MemTotal", "MemAvailable"):
            number, unit = value.split()
            if unit != "kB":
                raise Refusal("invalid Linux memory units")
            fields[key] = int(number)
    total, available = fields["MemTotal"], fields["MemAvailable"]
    load = float((proc / "loadavg").read_text().split()[0])
    if total <= 0 or not 0 <= available <= total or not math.isfinite(load) or load < 0:
        raise Refusal("invalid Linux headroom readings")
    return {"source": "linux", "memory": {"freePercent": 100 * available / total,
            "availableMiB": available / 1024},
            "host": {"memoryMiB": total / 1024, "cores": os.cpu_count() or 1, "load1": load}}


def external_heavy_processes(names):
    """Read matching Linux PIDs across users, separately from owned processes.

    Never adopt these observations into the lease table or signal them.
    The kernel comm is an exact match, not argv text.
    """
    if not names:
        return {}
    rows = {}
    for directory in Path("/proc").iterdir():
        if not directory.name.isdigit():
            continue
        try:
            raw = (directory / "stat").read_text()
            fields = raw[raw.rfind(")") + 2:].split()
            if fields[0] == "Z":
                continue
            comm = (directory / "comm").read_text().rstrip("\n")
            if comm in names:
                rows[int(directory.name)] = {"name": comm, "start": fields[19]}
        except (OSError, ValueError, IndexError):
            # A process may exit during the snapshot.
            continue
    return rows


def matches(owner, table):
    return (owner.get("boot") == boot_id() and owner.get("pid") in table and
            table[owner["pid"]]["start"] == owner.get("start"))


def ancestors(pid, table):
    result = set()
    while pid in table and pid not in result:
        result.add(pid)
        pid = table[pid]["ppid"]
    return result


def group_exists(pgid):
    try:
        os.killpg(pgid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True


def private_dir(path):
    path = Path(path)
    if not path.is_absolute():
        raise Refusal("state and socket directories must be absolute")
    # Reject links at every existing component; do not tighten unrelated parents.
    for part in [path, *path.parents]:
        if part.is_symlink():
            raise Refusal(f"symlink in private path: {part}")
    path.mkdir(parents=True, exist_ok=True, mode=0o700)
    mode = path.stat()
    if mode.st_uid != os.getuid() or stat.S_IMODE(mode.st_mode) & 0o077:
        raise Refusal(f"directory must be owned by this user with mode 0700: {path}")
    return path


def atomic_json(path, value):
    path = Path(path)
    fd, temporary = tempfile.mkstemp(prefix=".resource-", dir=path.parent)
    try:
        with os.fdopen(fd, "w") as stream:
            json.dump(value, stream, separators=(",", ":"), allow_nan=False)
            stream.write("\n")
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temporary, path)
        directory = os.open(path.parent, os.O_RDONLY)
        try:
            os.fsync(directory)
        finally:
            os.close(directory)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def atomic_program(path, content):
    path = Path(path)
    if path.is_symlink():
        raise Refusal("refusing symlink installation target")
    fd, temporary = tempfile.mkstemp(prefix=".resource-program-", dir=path.parent)
    try:
        with os.fdopen(fd, "wb") as stream:
            stream.write(content)
            stream.flush()
            os.fchmod(stream.fileno(), 0o700)
            os.fsync(stream.fileno())
        os.replace(temporary, path)
        directory = os.open(path.parent, os.O_RDONLY)
        try:
            os.fsync(directory)
        finally:
            os.close(directory)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def config_digest(config):
    return hashlib.sha256(json.dumps(config, sort_keys=True).encode()).hexdigest()


def capacity(config, key):
    return config.get(key, math.inf if key == "maxHeavyJobs" else 0)


def capacity_relaxation(previous, config):
    if not isinstance(previous, dict):
        return False
    if any(type(previous.get(key)) is not int for key in CAPACITY_FIELDS if key != "maxHeavyJobs"):
        return False
    # Switching policy changes safety/cancellation semantics as well as capacity,
    # so it is never a capacity-only relaxation. This path only enables Full;
    # resident-only policy changes are checked separately at ledger recovery.
    fields = (*CAPACITY_FIELDS, "fullLevelEnabled")
    old_other = {key: value for key, value in previous.items() if key not in fields}
    new_other = {key: value for key, value in config.items() if key not in fields}
    full_increase = not previous.get("fullLevelEnabled", True) and config.get("fullLevelEnabled", True)
    return (config_digest(old_other) == config_digest(new_other) and
            (not previous.get("fullLevelEnabled", True) or config.get("fullLevelEnabled", True)) and
            all(capacity(config, key) >= capacity(previous, key) for key in CAPACITY_FIELDS) and
            (full_increase or any(capacity(config, key) > capacity(previous, key) for key in CAPACITY_FIELDS)))


def load_config(name):
    name = name or os.environ.get("FM_RESOURCE_CONFIG") or str(Path.home() / ".config/firstmate/host-budget.json")
    config = json.loads(Path(name).read_text())
    if not isinstance(config, dict):
        raise Refusal("host budget policy must be a JSON object")
    if config.get("schemaVersion") != 1:
        raise Refusal("only schemaVersion 1 is supported")
    if config.get("policyMode", "shadow") not in ("shadow", "on"):
        raise Refusal("invalid policyMode: expected shadow or on")
    if type(config.get("fullLevelEnabled", True)) is not bool:
        raise Refusal("invalid fullLevelEnabled")
    source = config.get("telemetrySource", "monitor")
    if source not in ("monitor", "linux"):
        raise Refusal("invalid telemetrySource: expected monitor or linux")
    if source == "linux" and (sys.platform != "linux" or config.get("policyMode") != "on"):
        raise Refusal("Linux telemetry requires Linux and policyMode=on")
    names = config.get("externalHeavyProcesses", [])
    if (not isinstance(names, list) or any(not isinstance(name, str) or not name or
            "/" in name or "\0" in name or "\n" in name for name in names) or
            len(set(names)) != len(names)):
        raise Refusal("invalid externalHeavyProcesses: expected unique exact process basenames")
    if names and sys.platform != "linux":
        raise Refusal("externalHeavyProcesses requires Linux")
    paths = ("stateDirectory", "socketPath") + (("monitorPath",) if source == "monitor" or "monitorPath" in config else ())
    for key in paths:
        if not isinstance(config.get(key), str) or not Path(config[key]).is_absolute():
            raise Refusal(f"configuration requires absolute {key}")
    if len(config["socketPath"].encode()) > 100:
        raise Refusal("Unix socket path exceeds portable 100-byte limit")
    for key, default, low, high in (("memoryMiB", 10240, 4096, 1048576),
            ("maxResidentWorkers", 12, 1, 128), ("recoverySeconds", 120, 120, 3600),
            ("graceSeconds", 5, 1, 60)):
        value = config.setdefault(key, default)
        if type(value) is not int or not low <= value <= high:
            raise Refusal(f"invalid {key}")
    if "maxHeavyJobs" in config and (type(config["maxHeavyJobs"]) is not int or config["maxHeavyJobs"] < 1):
        raise Refusal("invalid maxHeavyJobs: omit for headroom admission, or supply a positive emergency cap")
    digest = config_digest(config)
    return str(Path(name).resolve()), config, digest


def peer_uid(connection):
    if sys.platform == "darwin":
        uid, gid = ctypes.c_uint(), ctypes.c_uint()
        if ctypes.CDLL(None).getpeereid(connection.fileno(), ctypes.byref(uid), ctypes.byref(gid)):
            raise Refusal("cannot authenticate socket peer")
        return uid.value
    return struct.unpack("3i", connection.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))[1]


class AdmissionPolicy:
    """One measurement-to-level state machine, also used by offline replay.

    Levels step down immediately and recover one rung per cause-specific dwell.
    All clocks are supplied by the caller; this class never reads or signals a host.
    """
    def __init__(self, config, saved=None):
        self.config = config
        self.level = 0 if (saved or {}).get("level") == "Stop and cancel" else 1
        self.reason = "starting: fresh readings required"
        self.since = None
        self.recovering = None
        self.dwell = max(30, (saved or {}).get("dwellSeconds", 30))
        self.cause = (saved or {}).get("cause", "missing reading")
        self.emergency = (saved or {}).get("emergency")
        self.previous = None
        self.samples = collections.deque()
        self.sample_id = None
        self.swap_bad = 0
        self.portable = True
        self.workers_allowed = False

    def target(self, sample, now, mono, host_uptime, boot, emergency):
        self.portable = True
        self.workers_allowed = False
        self.emergency = emergency or self.emergency
        if self.config.get("telemetrySource") == "linux":
            if self.emergency:
                return 0, "persistent emergency latch requires inspected evidence and explicit clear", "heat", 240
            if not isinstance(sample, dict) or sample.get("source") != "linux":
                return 1, "Linux headroom readings unavailable", "missing reading", 30
            self.portable = False
            self.workers_allowed = True
            return (4 if self.config.get("fullLevelEnabled", True) else 3), "ready", "ready", 0
        changed = False
        continuity_error = None
        try:
            if sample["schemaVersion"] != 1 or sample["lifecycle"] != "running" or sample["bootSessionUUID"] != boot:
                raise Refusal("monitor continuity is unavailable")
            age = now - float(sample["timestamp"])
            uptime_age = host_uptime - float(sample["uptimeSeconds"])
            if not math.isfinite(age) or not math.isfinite(uptime_age) or not -1 <= age <= 10 or not -1 <= uptime_age <= 10:
                raise Refusal("stale or future monitor sample")
            if not isinstance(sample["unavailable"], list) or not all(isinstance(item, str) for item in sample["unavailable"]):
                raise Refusal("monitor unavailable readings list is invalid")
            if sample["unavailable"]:
                raise Refusal("monitor has unavailable readings")
            monitor, sequence, source = sample["instanceUUID"], sample["sequence"], sample["power"]["source"]
            if not isinstance(monitor, str) or not monitor or type(sequence) is not int or source not in ("ac", "battery", "ups"):
                raise Refusal("monitor identity, sequence or source is unavailable")
            if self.previous:
                old_monitor, old_sequence, old_source, old_wall, old_uptime = self.previous
                if monitor == old_monitor and sequence < old_sequence:
                    raise Refusal("monitor sequence regressed")
                changed = (monitor != old_monitor or source != old_source or now - old_wall > 10 or
                           abs((now - old_wall) - (host_uptime - old_uptime)) > 1)
            self.previous = (monitor, sequence, source, now, host_uptime)
        except (ValueError, KeyError, TypeError, Refusal) as error:
            continuity_error = error
            changed = True
            self.previous = None
        if changed:
            self.samples.clear()
            self.swap_bad = 0
            self.sample_id = None
        # Known critical readings and the durable latch cannot be hidden by an
        # unrelated missing field. Stale data alone never clears that latch.
        if isinstance(sample, dict):
            thermal = sample.get("thermalState")
            memory = sample.get("memory")
            power = sample.get("power")
            pressure = memory.get("pressure") if isinstance(memory, dict) else None
            if thermal == "critical" or sample.get("thermalEmergencySleep") is True:
                self.emergency = self.emergency or {"timestamp": now, "cause": "critical thermal signal / emergency sleep"}
            if self.emergency:
                return 0, "persistent emergency latch requires inspected evidence and explicit clear", "heat", 240
            if pressure == "critical":
                if thermal == "serious" or sample.get("thermalWarning", False):
                    return 0, "critical memory pressure and thermal warning", "heat", 240
                return 0, "critical memory pressure", "memory", 60
            if isinstance(power, dict):
                battery = power.get("batteryPercent")
                heat = thermal == "serious" or bool(sample.get("thermalWarning", False))
                if type(battery) in (int, float) and 0 <= battery < 15:
                    return 0, "battery below 15% cancellation reserve", "heat" if heat else "power", 240 if heat else 30
                if power.get("source") in ("battery", "ups") and sample.get("lidClosed") is True:
                    return 0, "lid closed on battery", "heat" if heat else "power", 240 if heat else 30
            if thermal == "serious" or sample.get("thermalWarning", False):
                return 1, "serious thermal / OS thermal warning", "heat", 240
        elif self.emergency:
            return 0, "persistent emergency latch requires inspected evidence and explicit clear", "heat", 240
        try:
            if continuity_error:
                raise continuity_error
            if not isinstance(sample, dict):
                raise Refusal("monitor reading missing or malformed")
            if sample["schemaVersion"] != 1 or sample["lifecycle"] != "running":
                raise Refusal("monitor schema or lifecycle is unavailable")
            if sample["bootSessionUUID"] != boot:
                raise Refusal("old-boot monitor sample")
            age = now - float(sample["timestamp"])
            uptime_age = host_uptime - float(sample["uptimeSeconds"])
            if not math.isfinite(age) or not math.isfinite(uptime_age) or not -1 <= age <= 10 or not -1 <= uptime_age <= 10:
                raise Refusal("stale or future monitor sample")
            if thermal not in ("nominal", "fair") or pressure not in ("normal", "warning"):
                raise Refusal(f"thermal={thermal} memory={pressure}")
            battery, swap = power["batteryPercent"], memory["swapUsedBytes"]
            if type(battery) not in (int, float) or not 0 <= battery <= 100:
                raise Refusal("battery reading is unavailable")
            if type(swap) not in (int, float) or not math.isfinite(swap) or swap < 0:
                raise Refusal("swap reading is unavailable")
            source = power["source"]
            if source not in ("ac", "battery", "ups") or type(power["isCharging"]) is not bool:
                raise Refusal("power source is unavailable")
            watts = power["adapterWatts"]
            if source == "ac" and (type(watts) not in (int, float) or not math.isfinite(watts) or watts <= 0):
                raise Refusal("negotiated AC supply is unavailable")
            if type(sample["lidClosed"]) is not bool:
                raise Refusal("lid reading is unavailable")
            monitor, sequence = sample["instanceUUID"], sample["sequence"]
            if not isinstance(monitor, str) or not monitor or type(sequence) is not int:
                raise Refusal("monitor identity or sequence is unavailable")
            while len(self.samples) > 1 and mono - self.samples[1][0] >= 60:
                self.samples.popleft()
            if (monitor, sequence) != self.sample_id:
                self.samples.append((mono, swap, battery))
                if mono - self.samples[0][0] >= 60:
                    self.swap_bad = self.swap_bad + 1 if swap - self.samples[0][1] >= 256 * 1024 * 1024 else 0
                self.sample_id = (monitor, sequence)
            draining = battery < self.samples[0][2]
            growing = swap > self.samples[0][1]
            self.portable = source != "ac" or draining
            if changed:
                return 1, "source, monitor or observation continuity changed", "missing reading", 30
            if sample["lidClosed"] and self.portable:
                return 0, "lid closed without wall power", "power", 30
            if battery < 30:
                self.workers_allowed = True
                return 1, "battery below 30% admission reserve", "power", 30
            if sample.get("performanceWarning", False):
                return 1, "secondary OS performance warning", "heat", 240
            if self.swap_bad >= 1:
                return 1, "swap growth under memory pressure", "memory", 60
            if source == "ac" and draining and mono - self.samples[0][0] >= 60:
                return 1, "sustained AC battery discharge", "power", 30
            self.workers_allowed = True
            if pressure == "warning" and growing:
                return 1, "memory warning with growing swap: compute held", "memory", 60
            if pressure == "warning":
                return 2, "memory warning: small jobs only", "memory", 60
            if thermal == "nominal" and source == "ac" and not draining and self.config.get("fullLevelEnabled", True):
                return 4, "ready", "ready", 0
            return 3, "ready", "ready", 0
        except (ValueError, KeyError, TypeError, Refusal) as error:
            return 1, str(error), "missing reading", 30

    def update(self, sample, now, mono, host_uptime, boot, emergency=None):
        target, reason, cause, dwell = self.target(sample, now, mono, host_uptime, boot, emergency)
        old_level, old_reason = self.level, self.reason
        if cause != "ready" and dwell > self.dwell:
            # A warning encountered during staged recovery still owns its
            # full dwell, even when its target is above the current level.
            self.cause, self.dwell = cause, dwell
            self.recovering = None
        if target <= self.level:
            self.level = target
            self.recovering = None
            if cause != "ready":
                if dwell >= self.dwell:
                    self.cause, self.dwell = cause, dwell
            else:
                self.cause, self.dwell = "missing reading", 30
            self.reason = reason
        else:
            if self.recovering is None:
                self.recovering = mono
            if mono - self.recovering >= self.dwell:
                self.level += 1
                self.recovering = mono if self.level < target else None
            if self.level < target:
                self.reason = f"recovery hysteresis: {self.dwell}s after {self.cause} per level"
            else:
                self.reason = reason
                if cause == "ready":
                    self.cause, self.dwell = "missing reading", 30
                elif dwell >= self.dwell:
                    self.cause, self.dwell = cause, dwell
        if self.since is None or (self.level, self.reason) != (old_level, old_reason):
            self.since = now
        next_step = now + max(0, self.dwell - (mono - self.recovering)) if self.recovering is not None else None
        slots = 0 if self.level < 2 else (self.config.get("maxHeavyJobs") if self.level == 4 else 1)
        workers = 0 if self.level < 2 else 2 if self.level == 2 or self.portable else 4
        return {"level": LEVELS[self.level], "reason": self.reason, "since": self.since,
                "nextStepUp": next_step, "heavySlots": slots, "cpuWorkers": workers,
                "smallOnly": self.level == 2, "cancel": self.level == 0,
                "workersAllowed": self.level >= 2 and self.workers_allowed, "portable": self.portable,
                "cause": self.cause, "dwellSeconds": self.dwell, "emergency": self.emergency}


class Budget:
    def __init__(self, config, digest, power_log_reader=None):
        self.config, self.digest = config, digest
        self.power_log_reader = power_log_reader or (thermal_sleep_log if sys.platform == "darwin" else None)
        self.root = private_dir(config["stateDirectory"])
        self.path = self.root / "ledger.json"
        if (self.root / "owner.lock").is_symlink() or self.path.is_symlink():
            raise Refusal("symlink in recovery ledger/lock")
        inherited = os.environ.pop("FM_RESOURCE_OWNER_LOCK_FD", None)
        self.lock = os.fdopen(int(inherited), "a+") if inherited else open(self.root / "owner.lock", "a+")
        if inherited and os.fstat(self.lock.fileno()).st_ino != (self.root / "owner.lock").stat().st_ino:
            raise Refusal("inherited owner lock does not match ledger")
        os.set_inheritable(self.lock.fileno(), False)
        os.chmod(self.root / "owner.lock", 0o600)
        try:
            fcntl.flock(self.lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as error:
            raise Refusal("a per-user budget owner already holds the ledger") from error
        transition = None
        transition_kind = "host-budget-capacity-relaxed"
        if self.path.exists():
            self.data = json.loads(self.path.read_text())
            if self.data.get("schemaVersion") != 1:
                raise Refusal("unknown recovery ledger schema; preserve it for inspection")
            if self.data.get("pendingConfigWrite"):
                if (digest not in [self.data.get("configDigest"), *self.data.get("compatibleConfigDigests", [])] or
                        config_digest(self.data["configPolicy"]) != self.data["configDigest"]):
                    raise Refusal("incomplete policy activation conflicts with current config")
                atomic_json(self.data.pop("pendingConfigWrite"), self.data["configPolicy"])
                config, digest = self.data["configPolicy"], self.data["configDigest"]
                self.config, self.digest = config, digest
            if self.data.get("configDigest") != digest:
                previous = self.data.get("configPolicy")
                verified = isinstance(previous, dict) and config_digest(previous) == self.data.get("configDigest")
                relaxed = verified and capacity_relaxation(previous, config)
                policy_fields = (*CAPACITY_FIELDS, "policyMode", "fullLevelEnabled")
                resident_change = (verified and bool(self.data["leases"]) and not self.data["queue"] and
                    all(lease["class"] == "worker" for lease in self.data["leases"].values()) and
                    all(capacity(config, key) >= capacity(previous, key) for key in CAPACITY_FIELDS) and
                    {k: v for k, v in previous.items() if k not in policy_fields} ==
                    {k: v for k, v in config.items() if k not in policy_fields})
                empty_change = (verified and not self.data["leases"] and not self.data["queue"] and
                    {k: v for k, v in previous.items() if k not in policy_fields} ==
                    {k: v for k, v in config.items() if k not in policy_fields})
                if not relaxed and not empty_change and not resident_change:
                    self.lock.close()
                    raise Refusal("policy changed; reconcile the existing ledger before changing configuration")
                old_capacity = {key: previous.get(key) for key in CAPACITY_FIELDS}
                new_capacity = {key: config.get(key) for key in CAPACITY_FIELDS}
                if previous.get("fullLevelEnabled", False) != config.get("fullLevelEnabled", False):
                    old_capacity["fullLevelEnabled"] = previous.get("fullLevelEnabled", False)
                    new_capacity["fullLevelEnabled"] = config.get("fullLevelEnabled", False)
                transition = f"capacity relaxed: {json.dumps(old_capacity, sort_keys=True)} -> {json.dumps(new_capacity, sort_keys=True)}"
                # Running controllers retain the digest loaded at launch. Only
                # policies in this verified relaxation/resident-only change
                # chain remain compatible.
                if relaxed or resident_change:
                    self.data.setdefault("compatibleConfigDigests", []).append(self.data["configDigest"])
                else:
                    transition_kind = "host-budget-policy-changed"
                    transition = (f"empty-ledger policy change: mode={previous.get('policyMode', 'shadow')} -> "
                                  f"{config.get('policyMode', 'shadow')}; capacity={old_capacity} -> {new_capacity}")
                    self.data["compatibleConfigDigests"] = []
                    # Keep the emergency evidence, but restart observation and
                    # recovery under the chosen policy with its retained cause.
                self.data["configDigest"] = digest
        else:
            self.data = {"schemaVersion": 1, "configDigest": digest, "leases": {},
                         "queue": [], "emergency": None, "events": []}
        # A matching legacy digest proves this policy; a changed one cannot.
        self.data["configPolicy"] = config
        self.level_policy = AdmissionPolicy(config, self.data.get("levelPolicy"))
        self.decision = None
        self.saving_request = False
        self.last_metrics = -math.inf
        self.last_admission = self.data.get("lastAdmission", -math.inf) if self.data.get("admissionBoot") == boot_id() else -math.inf
        self.cpu_observations = {}
        self.host = None
        self.upgrade = None
        self.healthy_since = None
        # Thermal signals or a persisted emergency latch lengthen the next recovery.
        self.thermal_hold = False
        self.source = None
        self.monitor_id = None
        self.sample_id = None
        self.last_uptime = None
        self.last_wall = None
        self.last_sequence = None
        self.swap = collections.deque()
        self.battery_history = collections.deque()
        self.battery_source = None
        self.battery_sample_id = None
        self.battery_last_wall = None
        self.battery_last_uptime = None
        self.swap_bad = 0
        self.reason = "starting: reconciliation and recovery hysteresis required"
        self.priority_hold = None
        self.telemetry = None
        self.external_heavy = {}
        self.portable = True
        self.metrics = collections.deque(maxlen=900)
        metrics_file = self.root / "metrics.json"
        if metrics_file.exists():
            for sample in json.loads(metrics_file.read_text()):
                if time.time() - 1800 <= sample["timestamp"] <= time.time() + 1:
                    self.metrics.append(sample)
        # Class-wide peaks made every job of a class pay for the largest one
        # ever seen. They are dropped, not carried over as anyone's floor.
        self.data.pop("classPeakMiB", None)
        self.data.setdefault("taskPeakMiB", {})
        for metric in self.metrics:
            for job in metric.get("jobs", []):
                rss = job.get("rssKiB", 0)
                if type(rss) in (int, float) and math.isfinite(rss) and rss > 0:
                    self.learn_peak(job.get("class"), job.get("task"), math.ceil(rss / 1024), metric.get("timestamp"))
        for lease in self.data["leases"].values():
            self.learn_peak(lease["class"], lease.get("task"), lease.get("peakMiB", 0))
        self.exception = None
        self.hold_since = None
        self.hold_notified = False
        self.table = process_table()
        self.reconcile()
        if transition is not None:
            self.record_event(transition_kind, transition)
        self.save()

    def save(self):
        if not self.saving_request:
            atomic_json(self.path, self.data)

    def event(self, reason):
        held = 0
        if reason == "ready":
            self.hold_since = None
            self.hold_notified = False
        else:
            if self.hold_since is None:
                self.hold_since = time.monotonic()
            held = max(0, time.monotonic() - self.hold_since)
        overdue = held > HOLD_ALERT_SECONDS
        if reason != self.exception or (overdue and not self.hold_notified):
            self.exception = reason
            # Quarantine remains visible on leases; its flicker is not a
            # change of admission cause and must not restart the hold clock.
            quarantined = sum(bool(l.get("quarantined")) for l in self.data["leases"].values())
            note = f"; {quarantined} unverified process group(s) quarantined" if quarantined else ""
            self.record_event("host-budget-transition", reason + note,
                **({"heldSeconds": held} if reason != "ready" else {}))
            if overdue:
                self.hold_notified = True

    def record_event(self, event, reason, **fields):
        now = time.time()
        self.data["events"].append({"timestamp": now, "reason": reason})
        self.data["events"] = self.data["events"][-100:]
        record = json.dumps({"timestamp": datetime.datetime.fromtimestamp(now, datetime.timezone.utc).isoformat().replace("+00:00", "Z"),
            "event": event, "reason": reason, **fields})
        with open(self.root / "transitions.jsonl", "a") as stream:
            stream.write(record + "\n")
            stream.flush()
            os.fsync(stream.fileno())
        print(record, flush=True)

    def orphaned(self, controller, parent):
        return parent != 1 and self.table[controller["pid"]]["ppid"] == 1

    def draining(self, battery):
        return bool(self.battery_history) and battery < self.battery_history[0][1]

    def cleanup_browser(self, token, lease):
        directory = self.root / "browser-jobs" / token
        if not directory.exists():
            return
        private_dir(directory.parent)
        private_dir(directory)
        manifest = json.loads((directory / "manifest.json").read_text())
        if (manifest.get("lease") != token or manifest.get("boot") != lease["controller"]["boot"] or
                manifest.get("profile") != str(directory / "profile")):
            raise Refusal("browser cleanup ownership mismatch")
        shutil.rmtree(directory)

    def reconcile(self):
        self.table = process_table()
        queue = [r for r in self.data["queue"] if matches(r["controller"], self.table)]
        for r in queue:
            r.setdefault("parent", self.table[r["controller"]["pid"]]["ppid"])
        self.data["queue"] = [r for r in queue if not self.orphaned(r["controller"], r["parent"])]
        for token, lease in list(self.data["leases"].items()):
            group = lease.get("group")
            controller_live = matches(lease["controller"], self.table)
            if not controller_live and not group:
                self.cleanup_browser(token, lease)
                del self.data["leases"][token]
                continue
            if controller_live:
                lease.setdefault("parent", self.table[lease["controller"]["pid"]]["ppid"])
            if controller_live and self.orphaned(lease["controller"], lease["parent"]) and not group:
                self.cleanup_browser(token, lease)
                del self.data["leases"][token]
                continue
            if group:
                # Keep known descendants, adding group members only while a
                # verified member anchors that group. Unknown groups quarantine.
                known = [member for member in lease.get("members", [group]) if matches(member, self.table)]
                members = set()
                quarantined = False
                browser_groups = []
                for tracked in [group, *lease.get("browserGroups", [])]:
                    pgid = tracked["pid"]
                    current = [pid for pid, row in self.table.items() if row["pgid"] == pgid]
                    if any(self.table[owner["pid"]]["pgid"] == pgid for owner in known):
                        members.update(current)
                        if tracked != group:
                            browser_groups.append(tracked)
                    elif current or group_exists(pgid):
                        quarantined = True
                        if tracked != group:
                            browser_groups.append(tracked)
                if members or quarantined:
                    lease["members"] = [identity(pid, self.table) for pid in members]
                    lease["quarantined"] = quarantined
                    if "browserGroups" in lease:
                        lease["browserGroups"] = browser_groups
                else:
                    self.cleanup_browser(token, lease)
                    del self.data["leases"][token]
        self.notify_long_held()

    def notify_long_held(self):
        for token, lease in self.data["leases"].items():
            if lease["class"] != "exclusive" or lease.get("longHeldNotified"):
                continue
            held = max(0, time.monotonic() - lease["acquired"])
            if held <= LONG_HELD_EXCLUSIVE_SECONDS:
                continue
            owner = lease["controller"]
            reason = (f"lease={token} pid={owner['pid']} task={lease.get('task', 'unknown')} "
                f"class={lease['class']} held={int(held)}s: exclusive lease held past "
                f"{LONG_HELD_EXCLUSIVE_SECONDS}s")
            self.record_event("host-budget-long-held", reason)
            lease["longHeldNotified"] = True
            self.save()

    def check_sleep_gap(self, now, host_uptime, sample):
        if self.power_log_reader is None:
            return
        previous = self.data.get("powerLogSample")
        current = {"wall": now, "uptime": host_uptime, "boot": boot_id()}
        if isinstance(sample, dict):
            stamp, sequence = sample.get("timestamp"), sample.get("sequence")
            if (type(stamp) in (int, float) and math.isfinite(stamp) and
                    -1 <= now - stamp <= 10 and type(sequence) is int and
                    isinstance(sample.get("instanceUUID"), str) and
                    sample.get("bootSessionUUID") == current["boot"]):
                current["monitor"] = {"timestamp": stamp, "sequence": sequence,
                    "instance": sample["instanceUUID"], "boot": sample["bootSessionUUID"]}
        gap = False
        pending = self.data.get("powerLogPendingSince")
        if previous:
            elapsed = now - previous["wall"]
            gap = (previous["boot"] != current["boot"] or elapsed > 10 or
                abs(elapsed - (host_uptime - previous["uptime"])) > 1)
            before, after = previous.get("monitor"), current.get("monitor")
            if before and after:
                gap = gap or (before["instance"] != after["instance"] or
                    before["boot"] != after["boot"] or
                    after["timestamp"] - before["timestamp"] > 10 or
                    after["sequence"] < before["sequence"] or
                    after["sequence"] - before["sequence"] > 10)
            if gap:
                since = min(previous["wall"], before["timestamp"] if before else previous["wall"])
                pending = since if pending is None else min(pending, since)
            # Retain the last monitor observation through missing/stale input.
            if "monitor" not in current and before:
                current["monitor"] = before
        self.data["powerLogSample"] = current
        if pending is not None:
            checked = self.data.get("powerLogCheck", {})
            if checked.get("state") != "unavailable" or now - checked["checkedAt"] >= 10:
                if checked.get("state") in ("clear", "emergency"):
                    boundary = (checked["timestamp"] + 1 if checked["state"] == "emergency"
                        else math.floor(checked["checkedAt"]))
                    pending = max(pending, boundary)
                pending = max(pending, self.data.get("powerLogConsumedThrough", pending - 1) + 1)
                result = self.power_log_reader(pending, now)
                self.data["powerLogCheck"] = result
                if result["state"] == "emergency":
                    self.data["emergency"] = self.data["emergency"] or {
                        "timestamp": result["timestamp"],
                        "cause": "Thermal Emergency Sleep at " + result["logTimestamp"]}
                    self.thermal_hold = True
                    self.data["powerLogConsumedThrough"] = result["timestamp"]
                if result["state"] != "unavailable":
                    pending = None
            self.data["powerLogPendingSince"] = pending
            self.save()

    def policy(self):
        read_error = None
        try:
            if self.config.get("telemetrySource") == "linux":
                sample = linux_headroom()
                self.host = sample["host"]
            else:
                sample = json.loads(Path(self.config["monitorPath"]).read_text())
        except (OSError, ValueError, KeyError, IndexError, Refusal) as error:
            sample = None
            read_error = str(error)
        self.policy_sample = sample
        self.policy_clock = {"wall": time.time(), "monotonic": time.monotonic(),
                             "uptime": uptime(), "boot": boot_id()}
        self.check_sleep_gap(self.policy_clock["wall"], self.policy_clock["uptime"], sample)
        self.decision = self.level_policy.update(sample, self.policy_clock["wall"],
            self.policy_clock["monotonic"], self.policy_clock["uptime"],
            self.policy_clock["boot"], self.data["emergency"])
        self.data["levelPolicy"] = self.decision
        if self.config.get("policyMode", "shadow") == "on":
            self.data["emergency"] = self.decision["emergency"]
            self.telemetry = sample if isinstance(sample, dict) else None
            self.portable = self.decision["portable"]
            return self.decision["reason"], self.decision["cancel"]
        return self.legacy_policy(sample, read_error)

    def legacy_policy(self, sample, read_error=None):
        now, mono = time.time(), time.monotonic()
        cancel = False
        self.portable = True
        try:
            host_uptime = uptime()
            if read_error is not None:
                raise Refusal(read_error)
            if sample["schemaVersion"] != 1 or sample["lifecycle"] != "running":
                raise Refusal("monitor schema or lifecycle is unavailable")
            if sample["bootSessionUUID"] != boot_id():
                raise Refusal("old-boot monitor sample")
            age = now - float(sample["timestamp"])
            uptime_age = host_uptime - float(sample["uptimeSeconds"])
            if not math.isfinite(age) or not math.isfinite(uptime_age) or not -1 <= age <= 10 or not -1 <= uptime_age <= 10:
                raise Refusal("stale or future monitor sample")
            thermal = sample.get("thermalState")
            memory = sample.get("memory")
            pressure = memory.get("pressure") if isinstance(memory, dict) else None
            cancel = thermal == "critical" or pressure == "critical"
            if thermal in ("serious", "critical") or sample.get("thermalWarning", False):
                self.thermal_hold = True
            if sample.get("thermalEmergencySleep") is True or thermal == "critical":
                self.data["emergency"] = self.data["emergency"] or {"timestamp": now, "cause": "critical thermal signal / emergency sleep"}
            monitor_id, sequence = sample.get("instanceUUID"), sample.get("sequence")
            power = sample.get("power")
            power = power if isinstance(power, dict) else {}
            raw_unavailable = sample.get("unavailable")
            valid_unavailable = isinstance(raw_unavailable, list) and all(isinstance(item, str) for item in raw_unavailable)
            unavailable = [item for item in raw_unavailable if isinstance(item, str)] if isinstance(raw_unavailable, list) else []
            source = power.get("source")
            battery = power.get("batteryPercent")
            power_key = (monitor_id, source)
            valid_source = source in ("ac", "battery", "ups") and "power.source" not in unavailable
            battery_gap = (self.battery_last_wall is not None and
                (now - self.battery_last_wall > 10 or
                 abs((now - self.battery_last_wall) - (host_uptime - self.battery_last_uptime)) > 1))
            reset_battery = (battery_gap or (self.battery_source is not None and monitor_id != self.battery_source[0]) or
                    (valid_source and power_key != self.battery_source))
            while len(self.battery_history) > 1 and mono - self.battery_history[1][0] >= 60:
                self.battery_history.popleft()
            valid_battery = (type(battery) in (int, float) and 0 <= battery <= 100 and
                "power.batteryPercent" not in unavailable)
            portable = source in ("battery", "ups") or (source == "ac" and valid_battery and not reset_battery and self.draining(battery))
            if (sample.get("lidClosed") is True and "lidClosed" not in unavailable and
                    "power.source" not in unavailable and portable):
                cancel = True
            if not isinstance(monitor_id, str) or type(sequence) is not int:
                raise Refusal("monitor sequence is unavailable")
            if monitor_id == self.monitor_id and self.last_sequence is not None and sequence < self.last_sequence:
                raise Refusal("monitor sequence regressed")
            if (self.battery_sample_id is not None and monitor_id == self.battery_sample_id[0] and
                    sequence < self.battery_sample_id[1]):
                raise Refusal("monitor sequence regressed")
            if reset_battery:
                self.battery_history.clear()
                self.battery_sample_id = None
                self.battery_source = power_key if valid_source else None
            if valid_battery and valid_source and valid_unavailable:
                battery_sample_id = (monitor_id, sequence)
                if battery_sample_id != self.battery_sample_id:
                    self.battery_history.append((mono, battery))
                    self.battery_sample_id = battery_sample_id
                    self.battery_last_wall, self.battery_last_uptime = now, host_uptime
            if not isinstance(memory, dict) or not isinstance(sample.get("power"), dict):
                raise Refusal("monitor memory or power reading is unavailable")
            if not valid_unavailable:
                raise Refusal("monitor unavailable readings list is invalid")
            thermal, pressure = sample["thermalState"], sample["memory"]["pressure"]
            if sample["unavailable"]:
                raise Refusal("monitor has unavailable readings: " + ",".join(sample["unavailable"]))
            monitor_id = sample["instanceUUID"]
            sequence = sample["sequence"]
            source = (sample["power"]["source"], sample["power"]["adapterWatts"])
            if monitor_id != self.monitor_id or source != self.source or (self.last_wall is not None and (now - self.last_wall > 10 or abs((now - self.last_wall) - (host_uptime - self.last_uptime)) > 1)):
                self.healthy_since = None
                self.swap.clear()
                self.swap_bad = 0
            self.monitor_id, self.source, self.last_sequence = monitor_id, source, sequence
            self.last_uptime, self.last_wall = host_uptime, now
            self.telemetry = sample
            power = sample["power"]
            battery = power["batteryPercent"]
            if type(battery) not in (int, float) or not 0 <= battery <= 100:
                raise Refusal("battery reading is unavailable")
            if power["source"] not in ("ac", "battery", "ups") or type(power["isCharging"]) is not bool:
                raise Refusal("power source is unavailable")
            if power["source"] == "ac" and (type(power["adapterWatts"]) not in (int, float) or power["adapterWatts"] <= 0):
                raise Refusal("negotiated AC supply is unavailable")
            while len(self.swap) > 1 and mono - self.swap[1][0] >= 60:
                self.swap.popleft()
            self.portable = power["source"] != "ac" or self.draining(battery)
            lid_closed = sample.get("lidClosed")
            if (thermal == "critical" or pressure == "critical" or battery < 15 or
                    (lid_closed is True and self.portable)):
                cancel = True
            if thermal not in ("nominal", "fair") or pressure not in ("normal", "warning"):
                raise Refusal(f"thermal={thermal} memory={pressure}")
            if type(lid_closed) is not bool or (lid_closed and self.portable):
                raise Refusal("portable lid is closed or unknown")
            if battery < 30 and pressure == "normal":
                raise Refusal("battery below 30% admission reserve")
            if sample.get("performanceWarning", False) or sample.get("thermalWarning", False):
                raise Refusal("secondary OS performance/thermal warning")
            swap = sample["memory"]["swapUsedBytes"]
            if type(swap) not in (int, float) or not math.isfinite(swap) or swap < 0:
                raise Refusal("swap reading is unavailable")
            sample_id = (monitor_id, sequence)
            if sample_id != self.sample_id:
                self.swap.append((mono, swap, battery))
                if self.swap and mono - self.swap[0][0] >= 60:
                    growth = swap - self.swap[0][1]
                    self.swap_bad = self.swap_bad + 1 if growth >= 256 * 1024 * 1024 else 0
                self.sample_id = sample_id
            if self.swap_bad >= 2:
                raise Refusal("sustained swap growth >=256 MiB/60s")
            if power["source"] == "ac" and self.draining(battery) and mono - self.swap[0][0] >= 60:
                raise Refusal("sustained AC battery discharge")
            if self.data["emergency"]:
                self.thermal_hold = True
                raise Refusal("persistent emergency latch requires inspected evidence and explicit clear")
            # Validate the whole sample before allowing resident workers under
            # warning pressure; heavy compute still requires normal pressure.
            if pressure == "warning":
                raise Refusal(MEMORY_WARNING)
            # Fair is the ordinary state of a busy Mac below throttling, so it
            # counts toward recovery; serious or critical already refused above.
            # After a thermal hold, a doubled dwell keeps the load that heated
            # the Mac from re-admitting at once and oscillating.
            window = self.config["recoverySeconds"] * (2 if self.thermal_hold else 1)
            if self.healthy_since is None:
                self.healthy_since = mono
            if mono - self.healthy_since < window:
                return f"recovery hysteresis: {window}s stable nominal-or-fair thermal, normal memory and source required", cancel
            self.thermal_hold = False
            return "ready", cancel
        except (OSError, ValueError, KeyError, TypeError, Refusal) as error:
            self.healthy_since = None
            if self.data["emergency"]:
                self.thermal_hold = True
                return "persistent emergency latch requires inspected evidence and explicit clear", True
            return str(error), cancel

    def tick(self):
        self.saving_request = True
        try:
            self.tick_once()
        finally:
            self.saving_request = False
            self.save()

    def tick_once(self):
        self.reconcile()
        if self.config.get("externalHeavyProcesses") or self.external_heavy:
            self.external_heavy = external_heavy_processes(self.config.get("externalHeavyProcesses", []))
        self.activate_pending_policy()
        self.host = host_capacity()
        self.observe_cpu()
        self.reason, cancel = self.policy()
        if cancel:
            for lease in self.data["leases"].values():
                if lease["class"] != "worker":
                    lease.setdefault("cancelAt", time.monotonic())
        for lease in self.data["leases"].values():
            if "cancelAt" in lease:
                self.signal_lease(lease, signal.SIGKILL if time.monotonic() - lease["cancelAt"] >= self.config["graceSeconds"] else signal.SIGTERM)
        self.admit()
        self.event(self.reason)
        usage = [{"lease": token, "class": lease["class"], "task": lease.get("task"), "rssKiB": sum(
            self.table[m["pid"]]["rssKiB"] for m in lease.get("members", []) if matches(m, self.table)),
            "cpu": [self.table[m["pid"]].get("cpuSeconds")
                    for m in lease.get("members", []) if matches(m, self.table)]}
            for token, lease in self.data["leases"].items()]
        for job in usage:
            if job["rssKiB"] > 0:
                peak = math.ceil(job["rssKiB"] / 1024)
                self.learn_peak(job["class"], job["task"], peak)
                self.data["leases"][job["lease"]]["peakMiB"] = max(
                    self.data["leases"][job["lease"]].get("peakMiB", 0), peak)
        policy_record = {"timestamp": time.time(), "mode": self.config.get("policyMode", "shadow"),
                         "decision": self.reason, "cancel": cancel,
                         "policy": self.decision, "sample": self.policy_sample,
                         "clock": self.policy_clock}
        self.log_policy(policy_record)
        self.metrics.append({"timestamp": time.time(), "reason": self.reason,
            "policy": self.decision,
            "power": self.telemetry.get("power") if self.telemetry else None,
            "thermal": self.telemetry.get("thermalState") if self.telemetry else None,
            "memory": self.telemetry.get("memory") if self.telemetry else None, "jobs": usage})
        if time.monotonic() - self.last_metrics >= 30:
            atomic_json(self.root / "metrics.json", list(self.metrics))
            self.last_metrics = time.monotonic()
        self.save()

    def log_policy(self, record):
        path = self.root / "policy.jsonl"
        archive = self.root / "policy.jsonl.1"
        try:
            if self.data.get("policyLogError"):
                record["previousLoggingError"] = self.data["policyLogError"]
            line = (json.dumps(record) + "\n").encode()
            if len(line) > POLICY_LOG_LIMIT:
                raise OSError("policy log capacity exhausted: observation exceeds log limit")
            if path.exists() and path.stat().st_size + len(line) > POLICY_LOG_LIMIT:
                if archive.exists() and time.time() - archive.stat().st_mtime < POLICY_LOG_RETENTION:
                    raise OSError("policy log capacity exhausted before 48-hour retention")
                os.replace(path, archive)
            with open(path, "ab") as stream:
                stream.write(line)
            self.data.pop("policyLogError", None)
        except OSError as error:
            self.data["policyLogError"] = str(error)
            print(f"fm-resource: policy observation missing: {error}", file=sys.stderr)

    def signal_lease(self, lease, sig):
        # Never signal a reused PID or an unverified group. Signal individual
        # verified members so an unrelated process cannot be collateral damage.
        if lease.get("quarantined"):
            return
        for member in lease.get("members", []):
            table = process_table()
            if matches(member, table):
                try:
                    os.kill(member["pid"], sig)
                except ProcessLookupError:
                    pass

    def heavy_slots(self):
        if self.config.get("policyMode", "shadow") == "on":
            slots = self.decision["heavySlots"] if self.decision else 0
            return math.inf if slots is None else slots
        return 1 if self.reason == "ready" else 0

    def activate_pending_policy(self):
        pending = self.data.get("pendingPolicy")
        if not pending:
            return
        name, current, digest = load_config(pending)
        if digest != self.digest:
            raise Refusal("pending policy config changed externally; inspect before activation")
        already_enabled = current.get("policyMode", "shadow") == "on"
        current.update(policyMode="on", fullLevelEnabled=True)
        if current.get("telemetrySource") != "linux" and not current.get("externalHeavyProcesses"):
            current.pop("maxHeavyJobs", None)
        self.data.setdefault("compatibleConfigDigests", []).append(self.digest)
        self.config, self.digest = current, config_digest(current)
        self.data.update(configPolicy=current, configDigest=self.digest)
        self.data.pop("pendingPolicy", None)
        # Ledger first: owner startup completes an interrupted config rename
        # without forgetting leases or emergency evidence.
        self.data["pendingConfigWrite"] = name
        atomic_json(self.path, self.data)
        atomic_json(name, current)
        self.data.pop("pendingConfigWrite", None)
        if already_enabled:
            self.level_policy.config = current
        else:
            self.level_policy = AdmissionPolicy(current, self.data.get("levelPolicy"))
        self.record_event("host-budget-policy-changed", "headroom policy activated without dropping leases")

    def observe_cpu(self):
        now = time.monotonic()
        for token, lease in self.data["leases"].items():
            if lease["class"] == "worker":
                continue
            readings = {}
            for member in lease.get("members", []):
                if matches(member, self.table):
                    value = self.table[member["pid"]].get("cpuSeconds")
                    if type(value) in (float, int) and math.isfinite(value):
                        readings[(member["pid"], member["start"])] = value
            before = self.cpu_observations.get(token)
            self.cpu_observations[token] = (now, readings)
            if not before or not readings or now <= before[0]:
                lease.pop("idleSince", None)
                lease["idleCPU"] = False
                continue
            delta = sum(max(0, value - before[1].get(key, 0)) for key, value in readings.items())
            if delta / (now - before[0]) < 0.02:
                lease.setdefault("idleSince", now)
                lease["idleCPU"] = now - lease["idleSince"] >= 600
                if lease["idleCPU"] and not lease.get("idleNotified"):
                    self.record_event("host-budget-possibly-hung", f"lease={token} task={lease.get('task', 'unknown')}: under 2% CPU for 10 minutes; reservation retained")
                    lease["idleNotified"] = True
            else:
                lease.pop("idleSince", None)
                lease["idleCPU"] = False
        self.cpu_observations = {token: value for token, value in self.cpu_observations.items()
                                 if token in self.data["leases"]}

    def headroom_allows(self, request, excluding=None, extra_memory=0, memory_only=False):
        # extra_memory counts a reservation about to be admitted ahead of request.
        if self.config.get("policyMode", "shadow") != "on":
            return True
        if not self.host or not self.telemetry:
            return False
        memory = self.telemetry.get("memory")
        if not isinstance(memory, dict):
            return False
        free = memory.get("freePercent")
        if type(free) not in (float, int) or not math.isfinite(free) or not 0 <= free <= 100:
            return False
        now = time.monotonic()
        pending = 0
        cpu = 0
        concurrent = bool(self.external_heavy)
        candidate = request["memoryMiB"]
        for token, lease in self.data["leases"].items():
            rss = sum(self.table[m["pid"]]["rssKiB"] / 1024
                      for m in lease.get("members", []) if matches(m, self.table))
            if token == excluding:
                candidate = max(0, candidate - rss)
                continue
            if now - lease.get("reservationUpdated", lease["acquired"]) < 60:
                pending += max(0, lease["memoryMiB"] - rss)
            if lease["class"] != "worker":
                concurrent = True
                if not lease.get("idleCPU"):
                    cpu += lease.get("cpuWorkers", 1)
        if free - 100 * (pending + extra_memory + candidate) / self.host["memoryMiB"] < 30:
            return False
        if memory_only or request["class"] == "worker":
            return True
        # Resident sessions raise load1 far beyond the CPU they use, so load
        # gates only work started beside other heavy work: with none running,
        # a job that fits in memory starts whatever load reads, and heavy
        # capacity never sits idle while work queues.
        load = self.host["load1"]
        return (math.isfinite(load) and (not concurrent or
                max(load, cpu) + self.cpu_workers() <= max(0, self.host["cores"] - 2)))

    def class_policy_allows(self, kind):
        # Level gates only; contention with running leases is class_allowed's.
        if not self.heavy_slots():
            return False
        return not (self.config.get("policyMode", "shadow") == "on" and
                    self.decision["smallOnly"] and kind not in SMALL_CLASSES)

    def class_allowed(self, kind, excluding=None):
        if not self.class_policy_allows(kind):
            return False
        if self.config.get("policyMode", "shadow") == "on":
            if kind == "exclusive" and self.external_heavy:
                return False
            if any(l["class"] != "worker" and (kind == "exclusive" or l["class"] == "exclusive")
                    for token, l in self.data["leases"].items() if token != excluding):
                return False
        return True

    def learn_peak(self, kind, task, peak, observed=None):
        if (kind not in CLASSES or kind == "worker" or not isinstance(task, str) or not task or
                type(peak) not in (int, float) or not math.isfinite(peak) or peak <= 0):
            return
        tasks = self.data.setdefault("taskPeakMiB", {}).setdefault(kind, {})
        entry = tasks.get(task)
        if not isinstance(entry, dict):
            entry = tasks[task] = {"peakMiB": 0, "observed": 0}
        entry["peakMiB"] = max(entry.get("peakMiB", 0), math.ceil(peak))
        stamp = time.time() if observed is None else observed
        entry["observed"] = max(entry.get("observed", 0), stamp if type(stamp) in (int, float) else 0)
        if len(tasks) > TASK_PEAK_LIMIT:
            for stale in sorted(tasks, key=lambda name: tasks[name].get("observed", 0))[:len(tasks) - TASK_PEAK_LIMIT]:
                del tasks[stale]

    def reservation(self, kind, task=None):
        entry = self.data.get("taskPeakMiB", {}).get(kind, {}).get(task) if isinstance(task, str) else None
        peak = entry.get("peakMiB") if isinstance(entry, dict) else None
        if (self.config.get("policyMode", "shadow") == "on" and kind != "worker" and
                type(peak) in (int, float) and math.isfinite(peak) and peak > 0):
            # 25% headroom, rounded up to 64 MiB, from the largest observed
            # process-tree RSS for this task in this class. A task without
            # history keeps the class default, never another task's peak.
            return max(64, math.ceil(peak * 1.25 / 64) * 64)
        return CLASSES[kind]

    def reservation_refusal(self, prefix, kind, memory, task):
        # The floor is this task's measured minimum, so an explicit reservation
        # that once fit can stop fitting after the task records a larger peak.
        minimum, limit = self.reservation(kind, task), self.config["memoryMiB"]
        if minimum > limit:
            return Refusal(f"{prefix}: task {task}'s measured {kind} minimum of {minimum} MiB exceeds "
                           f"the individual reservation limit of {limit} MiB, so no {kind} reservation fits")
        shown = f"{memory} MiB" if type(memory) is int else f"{memory!r}"
        return Refusal(f"{prefix}: {shown} is outside the allowed {kind} range of {minimum}-{limit} MiB "
                       f"for task {task} (its measured minimum, or the class default without history, "
                       f"up to the individual reservation limit)")

    def nested_refusal(self, kind, why):
        # A nested upgrade never waits while holding its lease: two upgrades
        # waiting on each other's leases would deadlock, and an outer stage
        # cannot queue behind itself. The caller re-queues at top level.
        return Refusal(f"nested {kind} upgrade refused, not queued: {why}; exit this stage and re-run "
                       f"that work as its own top-level `fm-resource-run run --class {kind}` job "
                       f"so it waits its turn in the queue")

    def cpu_workers(self):
        if self.config.get("policyMode", "shadow") == "on":
            return self.decision["cpuWorkers"] if self.decision else 0
        return 1 if self.portable else 2

    def memory_fits(self, request, extra):
        """Whether request still fits memory once extra MiB is admitted ahead of it."""
        if self.config.get("policyMode", "shadow") != "on":
            reserved = sum(l["memoryMiB"] for l in self.data["leases"].values())
            return reserved + extra + request["memoryMiB"] <= self.config["memoryMiB"]
        return self.headroom_allows(request, extra_memory=extra, memory_only=True)

    def admissible(self, request):
        leases = self.data["leases"]
        worker = request["class"] == "worker"
        if not worker and not self.class_allowed(request["class"]):
            return False
        adaptive = self.config.get("policyMode", "shadow") == "on"
        active_heavy = (len(self.external_heavy) if adaptive else 0) + sum(l["class"] != "worker" for l in leases.values())
        resident = sum(l["class"] == "worker" for l in leases.values())
        memory = sum(l["memoryMiB"] for l in leases.values())
        if (worker and resident >= self.config["maxResidentWorkers"]) or (not worker and active_heavy >= self.heavy_slots()) or (not adaptive and memory + request["memoryMiB"] > self.config["memoryMiB"]):
            return False
        if not self.headroom_allows(request):
            return False
        if adaptive and not worker and time.monotonic() - self.last_admission < 30:
            return False
        # Resident CLIs need their own admission check even without compute.
        if worker:
            if adaptive:
                return bool(self.decision and self.decision["workersAllowed"])
            if (self.telemetry is None or self.telemetry["memory"]["pressure"] not in ("normal", "warning") or self.reason not in ("ready", MEMORY_WARNING, "battery below 30% admission reserve") and not self.reason.startswith("recovery hysteresis")):
                return False
        return True

    def admit(self):
        leases = self.data["leases"]
        # Scan priority requests first, FIFO within each group. Otherwise
        # queued reservations do not consume capacity or prevent another class
        # from using its independently available cap. The first waiting
        # priority request the level policy could admit holds the next heavy
        # start and the memory it needs: later non-priority heavy requests wait,
        # and a worker waits if its reservation would leave that request short.
        # A request above the memory cap or outside the current level's classes
        # holds nothing, so it cannot starve other work. Running leases are
        # never touched.
        protected = None
        for request in sorted(self.data["queue"], key=lambda r: not r.get("priority")):
            worker = request["class"] == "worker"
            if request.get("automaticReservation"):
                request["memoryMiB"] = self.reservation(request["class"], request.get("task"))
            if request["memoryMiB"] > self.config["memoryMiB"]:
                continue
            if protected is not None and not request.get("priority") and (
                    not worker or not self.memory_fits(protected, request["memoryMiB"])):
                continue
            if not self.admissible(request):
                if (protected is None and request.get("priority") and not worker and
                        self.class_policy_allows(request["class"])):
                    protected = request
                continue
            lease = dict(request, acquired=time.monotonic(), heartbeat=time.monotonic(),
                         cpuWorkers=self.cpu_workers())
            leases[request["token"]] = lease
            self.data["queue"].remove(request)
            if not worker:
                self.last_admission = lease["acquired"]
                self.data["lastAdmission"] = self.last_admission
                self.data["admissionBoot"] = boot_id()
            self.save()  # Reservation reaches durable storage before response.
        self.priority_hold = protected
        self.notify_stuck()

    def notify_stuck(self):
        leases = list(self.data["leases"].values())
        for request in self.data["queue"]:
            if request.get("stuckNotified"):
                continue
            worker = request["class"] == "worker"
            memory_full = sum(l["memoryMiB"] for l in leases) + request["memoryMiB"] > self.config["memoryMiB"]
            resident_full = worker and sum(l["class"] == "worker" for l in leases) >= self.config["maxResidentWorkers"]
            holders = [l for l in leases if memory_full or
                (resident_full and l["class"] == "worker") or (not worker and l["class"] != "worker")]
            # A nested wrapper has a different PID from its parent stage.
            # Follow kernel ancestry as well as exact process identities.
            lineage = ancestors(request["controller"]["pid"], self.table)
            self_held = any(matches(owner, self.table) and owner["pid"] in lineage
                for lease in holders if worker or lease["class"] != "worker"
                for owner in [lease["controller"], *lease.get("members", [])])
            waited = max(0, time.monotonic() - request["queued"])
            if waited <= STUCK_QUEUE_SECONDS and not self_held:
                continue
            names = "; ".join(f"pid={owner['pid']} task={l.get('task', 'unknown')} class={l['class']}"
                for l in holders for owner in ([l["group"], *l.get("browserGroups", [])]
                    if l.get("group") else [l["controller"]]))
            hold = self.priority_hold
            if hold is not None and not request.get("priority"):
                names = "; ".join(filter(None, [names, f"queued priority request={hold['token']} task={hold['task']} class={hold['class']}"]))
            names = names or "none (admission policy: " + self.reason + ")"
            cause = "self-held lease" if self_held else "queue wait exceeded 10 minutes"
            reason = (f"request={request['token']} task={request['task']} class={request['class']} "
                f"waited={int(waited)}s: {cause}; holder: {names}")
            self.record_event("host-budget-stuck", reason)
            request["stuckNotified"] = True
            self.save()

    def handle(self, request):
        self.saving_request = True
        try:
            return self.handle_request(request)
        finally:
            self.saving_request = False
            self.save()  # Exactly one durable commit before any reply.

    def waiting_result(self, token, controller):
        lease = self.data["leases"].get(token)
        queued = next((q for q in self.data["queue"] if q["token"] == token), None)
        existing = lease or queued
        if existing is None:
            return {"ok": False, "error": "queued request is no longer active"}
        if existing["controller"] != controller:
            return {"ok": False, "error": "nonce belongs to another controller"}
        return {"ok": True, "state": "leased" if lease else "queued", "reason": self.reason,
                "cpuWorkers": lease.get("cpuWorkers", self.cpu_workers()) if lease else self.cpu_workers()}

    def handle_request(self, request):
        if not isinstance(request, dict):
            raise Refusal("request must be a JSON object")
        if (request.get("configDigest") != self.digest and
                request.get("configDigest") not in self.data.get("compatibleConfigDigests", [])):
            raise Refusal("client policy differs from the single running owner")
        op = request.get("op")
        if op == "upgrade":
            # This is serialized with every acquisition, so there is no gap
            # between inspecting clients and accepting the handoff.
            occupants = [*self.data["leases"].values(), *self.data["queue"]]
            if any(item.get("restartProtocol") != 1 for item in occupants):
                return {"ok": True, "state": "waiting", "reason": "clients predate restart tolerance"}
            name, _, digest = load_config(request["configPath"])
            if digest != self.digest:
                raise Refusal("installation config differs from owner")
            source = Path(request["source"])
            if source.is_symlink() or source.stat().st_uid != os.getuid():
                raise Refusal("installation source must be owned by this user and not a symlink")
            content = source.read_bytes()
            if hashlib.sha256(content).hexdigest() != request["sha256"]:
                raise Refusal("installation source changed")
            compile(content, str(source), "exec")
            destination = private_dir(request["destination"])
            self.upgrade = {"content": content, "destination": destination, "configPath": name}
            self.data["pendingPolicy"] = name
            return {"ok": True, "state": "accepted"}
        # The tick owns full process reconciliation. Requests only refresh
        # identities they use, avoiding an O(host processes) scan per waiter.
        for key in ("controller", "group"):
            owner = request.get(key)
            if isinstance(owner, dict) and type(owner.get("pid")) is int:
                pid = owner["pid"]
                self.table.pop(pid, None)
                self.table.update(process_table([pid]))
        if op in ("inherit", "inherit-browser") and isinstance(request.get("controller"), dict):
            pid = request["controller"]["pid"]
            visited = set()
            while pid in self.table and pid not in visited:
                visited.add(pid)
                pid = self.table[pid]["ppid"]
                if pid > 0:
                    self.table.pop(pid, None)
                    self.table.update(process_table([pid]))
        if op in ("acquire", "inherit"):
            if self.config.get("externalHeavyProcesses") or self.external_heavy:
                self.external_heavy = external_heavy_processes(self.config.get("externalHeavyProcesses", []))
            # Recheck policy readings at every admission boundary so fresh
            # heat or pressure warnings do not wait for the next tick.
            self.reason, _ = self.policy()
            self.event(self.reason)
        if op == "status":
            decision = self.decision or {}
            def clock(value):
                return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(value)) if value is not None else "-"
            summary = (f"{clock(time.time())} {self.config.get('policyMode', 'shadow')}: "
                       f"{decision.get('level', 'Stop')} - {decision.get('reason', self.reason)}; "
                       f"since={clock(decision.get('since'))}; "
                       f"waiting={','.join(q['task'] for q in self.data['queue']) or 'none'}; "
                       f"earliest-step-up={clock(decision.get('nextStepUp'))}")
            return {"ok": True, "reason": self.reason, "portable": self.portable,
                "policy": decision, "summary": summary, "cpuWorkers": self.cpu_workers(),
                "reservationsMiB": {kind: self.reservation(kind) for kind in CLASSES},
                "taskReservationsMiB": {kind: {task: self.reservation(kind, task) for task in tasks}
                                        for kind, tasks in self.data.get("taskPeakMiB", {}).items()},
                "availableHeavySlots": None if math.isinf(self.heavy_slots()) else max(0, self.heavy_slots() - (len(self.external_heavy) if self.config.get("policyMode", "shadow") == "on" else 0) - sum(l["class"] != "worker" for l in self.data["leases"].values())),
                "externalHeavyProcesses": self.external_heavy,
                "restartProtocol": 1, "headroom": self.host,
                "pendingPolicy": self.data.get("pendingPolicy"),
                "leases": self.data["leases"],
                "queue": [{**item, "waitedSeconds": max(0, int(time.monotonic() - item["queued"]))}
                          for item in self.data["queue"]],
                "telemetry": self.telemetry, "events": self.data["events"], "emergency": self.data["emergency"],
                "powerLogCheck": self.data.get("powerLogCheck"), "policyLogError": self.data.get("policyLogError")}
        if op == "emergency":
            self.data["emergency"] = {"timestamp": time.time(), "cause": request["evidence"]}
            self.save()
            self.tick()
            return {"ok": True}
        if op == "clear-emergency":
            if len(request.get("evidence", "").strip()) < 12:
                raise Refusal("clearing requires an inspection note of at least 12 characters")
            self.data["emergency"] = None
            self.level_policy.emergency = None
            self.level_policy.recovering = None
            if self.data.get("levelPolicy"):
                self.data["levelPolicy"]["emergency"] = None
            self.healthy_since = None
            self.event("emergency cleared after inspection: " + request["evidence"])
            self.save()
            return {"ok": True}
        if op == "inherit-browser":
            owner = request["controller"]
            if not matches(owner, self.table):
                raise Refusal("browser controller boot/start identity does not match")
            lineage = ancestors(owner["pid"], self.table)
            for token, lease in self.data["leases"].items():
                manifest = self.root / "browser-jobs" / token / "manifest.json"
                if ("cancelAt" in lease or lease.get("quarantined") or not manifest.is_file() or
                        not any(matches(member, self.table) and member["pid"] in lineage
                            for member in lease.get("members", []))):
                    continue
                pgid = self.table[owner["pid"]]["pgid"]
                if pgid not in [g["pid"] for g in [lease["group"], *lease.get("browserGroups", [])]]:
                    if pgid not in lineage:
                        raise Refusal("browser bridge group is outside the caller's ancestry")
                    group = identity(pgid, self.table)
                    lease.setdefault("browserGroups", []).append(group)
                    lease["members"].append(group)
                self.save()
                return {"ok": True, "token": token, "task": lease["task"],
                    "manifest": json.loads(manifest.read_text())}
            return {"ok": True, "token": None}
        token = request.get("token")
        if not isinstance(token, str) or len(token) != 32 or any(c not in "0123456789abcdef" for c in token):
            raise Refusal("invalid request nonce")
        if op == "wait":
            controller = request["controller"]
            if not matches(controller, self.table):
                raise Refusal("controller boot/start identity does not match")
            return self.waiting_result(token, controller)
        if op == "acquire":
            controller = request["controller"]
            if not matches(controller, self.table):
                raise Refusal("controller boot/start identity does not match")
            existing = self.data["leases"].get(token) or next((q for q in self.data["queue"] if q["token"] == token), None)
            parent = request.get("parent", (existing or {}).get("parent", self.table[controller["pid"]]["ppid"]))
            if type(parent) is not int:
                raise Refusal("invalid controller parent pid")
            if self.orphaned(controller, parent):
                raise Refusal("orphaned controller cannot acquire a lease")
            if existing is None:
                kind = request["class"]
                if kind not in CLASSES:
                    raise Refusal("invalid workload class")
                task = request.get("task", "ad-hoc")
                memory = request.get("memoryMiB")
                minimum = self.reservation(kind, task)
                memory = minimum if memory is None else memory
                if type(memory) is not int or not minimum <= memory <= self.config["memoryMiB"]:
                    raise self.reservation_refusal("invalid or oversized reservation", kind, memory, task)
                priority = request.get("priority", False)
                if type(priority) is not bool or priority and kind == "worker":
                    raise Refusal("priority applies only to compute classes")
                self.data["queue"].append({"token": token, "controller": controller,
                    "parent": parent, "class": kind, "memoryMiB": memory,
                    "automaticReservation": request.get("memoryMiB") is None,
                    "priority": priority, "restartProtocol": request.get("restartProtocol", 0),
                    "task": task, "queued": time.monotonic()})
            elif existing["controller"] != controller:
                raise Refusal("nonce belongs to another controller")
            self.admit()
            self.save()
            return {"ok": True, "state": "leased" if token in self.data["leases"] else "queued", "reason": self.reason,
                    "waitProtocol": 1,
                    "cpuWorkers": self.data["leases"].get(token, {}).get("cpuWorkers", self.cpu_workers())}
        lease = self.data["leases"].get(token)
        if op == "cancel-queued":
            self.data["queue"] = [q for q in self.data["queue"] if q["token"] != token]
        elif lease is None and op == "release":
            return {"ok": True}
        elif lease is None:
            raise Refusal("lease is no longer active")
        elif op == "bind":
            group = request["group"]
            if lease.get("group") == group and matches(group, self.table):
                return {"ok": True, "cpuWorkers": lease["cpuWorkers"]}
            if (lease.get("group") or not matches(group, self.table) or
                    not matches(lease["controller"], self.table) or
                    self.table[group["pid"]]["pgid"] != group["pid"] or
                    self.table[group["pid"]]["ppid"] != lease["controller"]["pid"]):
                raise Refusal("group is already bound or is not a fresh process-group leader")
            lease["group"], lease["members"] = group, [group]
        elif op == "heartbeat":
            lease["heartbeat"] = time.monotonic()
        elif op == "cancel":
            lease.setdefault("cancelAt", time.monotonic())
            self.signal_lease(lease, signal.SIGTERM)
        elif op == "release":
            if lease.get("group"):
                raise Refusal("owned group still exists; reservation retained")
            self.cleanup_browser(token, lease)
            del self.data["leases"][token]
        elif op == "inherit":
            if lease["class"] == "worker" or "cancelAt" in lease or lease.get("quarantined"):
                raise Refusal("resident/cancelled/unverified leases cannot cover local compute")
            owner = request["controller"]
            groups = [lease.get("group", {}), *lease.get("browserGroups", [])]
            if not matches(owner, self.table) or self.table[owner["pid"]]["pgid"] not in [g.get("pid") for g in groups]:
                raise Refusal("inherited lease caller is outside its owned process group")
            kind = request.get("class", lease["class"])
            if kind not in CLASSES or kind == "worker":
                raise Refusal("invalid nested workload class")
            if self.config.get("policyMode", "shadow") == "on" and not self.class_allowed(kind, excluding=token):
                if not self.class_policy_allows(kind):
                    decision = self.decision or {}
                    raise self.nested_refusal(kind, "the current admission level holds new "
                        f"{kind} work ({decision.get('level', 'Stop')}: {decision.get('reason', self.reason)})")
                others = len(self.external_heavy) + sum(l["class"] != "worker" for k, l in self.data["leases"].items() if k != token)
                noun = "job" if self.external_heavy else "lease"
                raise self.nested_refusal(kind, f"exclusive work runs alone and {others} other heavy "
                    f"{noun}{'s' if others != 1 else ''} {'are' if others != 1 else 'is'} running")
            memory = request.get("memoryMiB")
            minimum = self.reservation(kind, lease.get("task"))
            memory = minimum if memory is None else memory
            if type(memory) is not int or not minimum <= memory <= self.config["memoryMiB"]:
                raise self.reservation_refusal("invalid nested reservation", kind, memory, lease.get("task"))
            if memory > lease["memoryMiB"]:
                # Atomic in-place upgrade, never acquire a second slot while
                # holding one. Refuse rather than wait if it cannot fit.
                others = sum(l["memoryMiB"] for k, l in self.data["leases"].items() if k != token)
                if ((self.config.get("policyMode", "shadow") != "on" and others + memory > self.config["memoryMiB"]) or
                    not self.headroom_allows({"class": kind, "memoryMiB": memory}, excluding=token)):
                    raise self.nested_refusal(kind, f"growing this lease from {lease['memoryMiB']} to "
                        f"{memory} MiB does not fit beside the running jobs")
                lease["memoryMiB"] = memory
                lease["reservationUpdated"] = time.monotonic()
            if (self.config.get("policyMode", "shadow") == "on" and
                    kind in LARGE_CLASSES and lease["class"] != "exclusive"):
                lease["class"] = kind
        else:
            raise Refusal("unknown request operation")
        self.save()
        return {"ok": True, "cpuWorkers": min(lease.get("cpuWorkers", self.cpu_workers()), self.cpu_workers()) if lease else self.cpu_workers()}


def serve(config, digest):
    budget = Budget(config, digest)
    path = Path(config["socketPath"])
    private_dir(path.parent)
    inherited_server = os.environ.pop("FM_RESOURCE_OWNER_SOCKET_FD", None)
    if not inherited_server and (path.exists() or path.is_symlink()):
        if not stat.S_ISSOCK(path.lstat().st_mode) or path.lstat().st_uid != os.getuid():
            raise Refusal("refusing to replace a non-owned socket path")
        probe = socket.socket(socket.AF_UNIX)
        try:
            probe.connect(str(path))
        except ConnectionRefusedError:
            path.unlink()  # Only while holding the ledger's lifetime flock.
        else:
            raise Refusal("another live socket owner exists")
        finally:
            probe.close()
    if inherited_server:
        server = socket.socket(fileno=int(inherited_server))
        if server.getsockname() != str(path):
            raise Refusal("inherited socket does not match owner")
        server.set_inheritable(False)
    else:
        server = socket.socket(socket.AF_UNIX)
        server.bind(str(path))
        os.chmod(path, 0o600)
        server.listen(64)
    stopping = False

    def stop(_sig, _frame):
        nonlocal stopping
        stopping = True
    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)
    waiting = {}

    def reply(connection, result):
        try:
            connection.sendall(json.dumps(result).encode() + b"\n")
        except OSError:
            pass
        finally:
            connection.close()

    def notify_waiters():
        # Admission and reconciliation already ran under the owner's ordinary
        # tick/request path. Waiting clients need no repeated policy reads,
        # acquisition mutations or ledger writes while nothing has changed.
        for connection, (token, controller) in list(waiting.items()):
            result = budget.waiting_result(token, controller)
            if result.get("state") != "queued":
                del waiting[connection]
                reply(connection, result)

    next_tick = 0
    try:
        while not stopping:
            if time.monotonic() >= next_tick:
                budget.tick()
                notify_waiters()
                next_tick = time.monotonic() + 2
            readable = select.select([server, *waiting], [], [], 0.2)[0]
            for connection in readable:
                if connection is not server:
                    # A waiter only reads its one reply. EOF or extra input
                    # closes this subscription, not the durable reservation.
                    waiting.pop(connection, None)
                    connection.close()
            if server not in readable:
                continue
            connection, _ = server.accept()
            try:
                connection.settimeout(1)
                request = None
                try:
                    if peer_uid(connection) != os.getuid():
                        raise Refusal("socket peer is not this user")
                    raw = b""
                    while not raw.endswith(b"\n") and len(raw) <= 65536:
                        chunk = connection.recv(65536 - len(raw) + 1)
                        if not chunk:
                            break
                        raw += chunk
                    if len(raw) > 65536:
                        raise Refusal("request too large")
                    request = json.loads(raw)
                    result = budget.handle(request)
                except (Refusal, ValueError, KeyError, TypeError, OSError) as error:
                    result = {"ok": False, "error": str(error)}
                if isinstance(request, dict) and request.get("op") == "wait" and result.get("state") == "queued":
                    waiting[connection] = (request["token"], request["controller"])
                else:
                    reply(connection, result)
            except BaseException:
                connection.close()
                raise
            notify_waiters()
            if budget.upgrade:
                upgrade = budget.upgrade
                target = upgrade["destination"] / "fm_resource.py"
                atomic_program(target, upgrade["content"])
                atomic_program(upgrade["destination"] / "fm-resource-run", (HERE / "fm-resource-run").read_bytes())
                budget.save()
                # Preserve the listening socket, its queued connections and the
                # ledger lock across exec. No second owner or admission gap.
                os.set_inheritable(budget.lock.fileno(), True)
                server.set_inheritable(True)
                # Accepted subscriptions are not inherited. Their clients
                # reconnect with the same nonce against the preserved ledger.
                for connection in waiting:
                    connection.close()
                env = dict(os.environ, FM_RESOURCE_OWNER_LOCK_FD=str(budget.lock.fileno()),
                           FM_RESOURCE_OWNER_SOCKET_FD=str(server.fileno()))
                os.execve(sys.executable, [sys.executable, str(target), "--config", upgrade["configPath"], "serve"], env)
    finally:
        # Stopping admission never frees a live reservation or restarts work.
        budget.save()
        for connection in waiting:
            connection.close()
        server.close()
        path.unlink(missing_ok=True)


def rpc(config, digest, *, wait=None, **request):
    """Run clients tolerate a bounded owner outage; explicit refusals stay fatal.

    Replays reuse the nonce and all mutation arguments. Bind/release are
    idempotent, including a restart after persistence but before acknowledgement.
    """
    deadline = time.monotonic() + 120
    while True:
        try:
            return rpc_once(config, digest, wait=wait, **request)
        except (FileNotFoundError, ConnectionRefusedError, ConnectionResetError,
                BrokenPipeError, EOFError):
            if request.get("op") == "wait" and wait is not None:
                if not wait():
                    raise InterruptedError("budget wait cancelled") from None
                # An idle subscription may have lasted hours. Reacquisition
                # starts the normal bounded outage recovery window now,
                # without charging healthy queue time against that window.
                raise AdmissionWaitDisconnected from None
            if wait is None or time.monotonic() >= deadline:
                raise Refusal("budget owner unavailable for restart recovery; compute is held") from None
            if not wait():
                raise InterruptedError("budget wait cancelled") from None
            time.sleep(min(2, max(0, deadline - time.monotonic())))


def rpc_once(config, digest, *, wait=None, **request):
    path = Path(config["socketPath"])
    if path.is_symlink():
        raise Refusal("budget service socket unsafe; compute is held")
    mode = path.stat()  # Missing socket is a recoverable owner outage.
    if mode.st_uid != os.getuid() or not stat.S_ISSOCK(mode.st_mode):
        raise Refusal("budget service socket unsafe; compute is held")
    with socket.socket(socket.AF_UNIX) as connection:
        timeout = float(os.environ.get("FM_RESOURCE_TEST_WAIT_SOCKET_TIMEOUT", "5")) if wait is not None else 5
        connection.settimeout(timeout)
        connection.connect(str(path))
        if peer_uid(connection) != os.getuid():
            raise Refusal("budget owner is not this user")
        connection.sendall(json.dumps(dict(request, configDigest=digest, restartProtocol=1)).encode() + b"\n")
        if request.get("op") == "wait":
            # Preserve the former acquisition loop's cancellation cadence.
            # This is a blocking socket wait, with no traffic to the owner.
            connection.settimeout(2)
        raw = b""
        reported = False
        while not raw.endswith(b"\n"):
            try:
                part = connection.recv(65536)
            except socket.timeout:
                if wait is None:
                    raise
                if not wait():
                    raise InterruptedError("budget wait cancelled") from None
                if not reported and request.get("op") != "wait":
                    notice = "fm-resource-run: held: budget response delayed; continuing to wait"
                    if not sys.stderr.isatty():
                        print(notice, file=sys.stderr, flush=True)
                    else:
                        # Never interrupt an agent's terminal with wait notices.
                        # Logging failure must not abandon a pending mutation.
                        try:
                            path = Path(config["stateDirectory"]) / "host-budget.log"
                            fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_APPEND | os.O_NOFOLLOW, 0o600)
                            with os.fdopen(fd, "a") as log:
                                print(notice, file=log)
                        except OSError:
                            pass
                    reported = True
                # Keep this connection and request: the owner may already have
                # durably acquired or bound the lease. A timeout alone must not
                # replay it; disconnection recovery reuses the same arguments.
                continue
            if not part:
                raise EOFError("owner disconnected before acknowledgement")
            if len(raw) > 4 * 1024 * 1024:
                raise Refusal("oversized owner reply")
            raw += part
    result = json.loads(raw)
    if wait is not None and not wait():
        raise InterruptedError("budget wait cancelled")
    if not result.get("ok"):
        raise Refusal(result.get("error", "invalid budget response"))
    return result


def validate_manifest(path, command, task):
    value = json.loads(Path(path).read_text())
    cwd = str(Path.cwd().resolve())
    if value.get("schemaVersion") != 1 or value.get("worktree") != cwd or not Path(cwd).is_dir():
        raise Refusal("recovery manifest directory mismatch")
    if value.get("argv") != command or value.get("task") != task or value.get("task") != os.environ.get("FM_TASK_ID", value.get("task")):
        raise Refusal("recovery manifest task/argv mismatch")
    branch = subprocess.run(["git", "symbolic-ref", "--short", "-q", "HEAD"], text=True, capture_output=True).stdout.strip()
    if value.get("branch", "") != branch:
        raise Refusal("recovery manifest branch mismatch")
    if not branch and value.get("detachedHead") != subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip():
        raise Refusal("recovery manifest detached revision mismatch")
    for key, expected in value.get("accountEnvironment", {}).items():
        if key not in ("CLAUDE_CONFIG_DIR", "PI_CODING_AGENT_DIR", "CODEX_HOME", "OPENCODE_CONFIG_DIR"):
            raise Refusal("unsupported account configuration axis")
        if (os.environ.get(key) or None) != expected or expected is not None and (not expected or not Path(expected).is_dir()):
            raise Refusal(f"recovery manifest account/config mismatch: {key}")
    if not value.get("accountLabel") or not value.get("task"):
        raise Refusal("recovery manifest needs explicit task and account label")
    return value


def write_command_adapter(path, name, executable, config_name):
    text = "#!/bin/sh\nexec " + " ".join(shlex.quote(v) for v in [sys.executable,
        str(Path(__file__).resolve()), "--config", str(Path(config_name).resolve()), "tool", "--name", name,
        "--executable", executable, "--"]) + ' "$@"\n'
    fd, temporary = tempfile.mkstemp(prefix=".adapter-", dir=path.parent)
    try:
        with os.fdopen(fd, "w") as stream:
            stream.write(text)
            os.fchmod(stream.fileno(), 0o700)
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def prepare(args, config_name):
    """Write task-owned launch material, never change a project or account."""
    directory = private_dir(args.directory)
    command = args.argv[1:] if args.argv and args.argv[0] == "--" else args.argv
    if not command:
        raise Refusal("prepare needs launch argv")
    cwd = str(Path(args.worktree).resolve(strict=True))
    branch = subprocess.run(["git", "-C", cwd, "symbolic-ref", "--short", "-q", "HEAD"], text=True, capture_output=True).stdout.strip()
    head = subprocess.check_output(["git", "-C", cwd, "rev-parse", "HEAD"], text=True).strip()
    account = {}
    for pair in args.account_env:
        key, separator, value = pair.partition("=")
        if not separator or key not in ("CLAUDE_CONFIG_DIR", "PI_CODING_AGENT_DIR", "CODEX_HOME", "OPENCODE_CONFIG_DIR") or value and not Path(value).is_dir():
            raise Refusal("account environment must name an existing explicit config directory")
        account[key] = str(Path(value).resolve()) if value else None
    manifest = {"schemaVersion": 1, "worktree": cwd, "branch": branch,
        "nonce": uuid.uuid4().hex, "detachedHead": head if not branch else None,
        "task": args.task, "accountLabel": args.account_label,
        "accountEnvironment": account, "argv": command}
    if not args.account_label or not args.task:
        raise Refusal("prepare requires explicit account label and task")
    atomic_json(directory / "manifest.json", manifest)
    shims = directory / "bin"
    private_dir(shims)
    tools = ("node", "npm", "npx", "pnpm", "yarn", "bun", "vitest", "playwright", "graphify",
             "make", "cmake", "ninja", "cargo", "go", "nix", "nix-build", "darwin-rebuild", "nixos-rebuild",
             "chrome-devtools-axi")
    for name in tools:
        executable = shutil.which(name)
        if executable:
            path = shims / name
            if path.exists() or path.is_symlink():
                raise Refusal("refusing to replace an existing task command adapter")
            write_command_adapter(path, name, executable, config_name)
    print(str(directory / "manifest.json"))


def node_options(command):
    """Return option positions, skipping operands of recognized value options."""
    values = {"-r", "--require", "--import", "--loader", "--experimental-loader", "-C", "--conditions",
        "--env-file", "--env-file-if-exists", "--test-concurrency", "--test-reporter",
        "--test-reporter-destination", "--test-name-pattern", "--test-skip-pattern", "--test-timeout",
        "--test-shard", "--test-coverage-exclude", "--test-coverage-include",
        "--test-coverage-lines", "--test-coverage-branches", "--test-coverage-functions", "--inspect-port",
        "--title", "--icu-data-dir", "--openssl-config",
        "--redirect-warnings", "--diagnostic-dir", "--report-directory", "--report-dir",
        "--report-filename", "--snapshot-blob", "--heap-prof-dir", "--heap-prof-name",
        "--heap-prof-interval", "--cpu-prof-dir", "--cpu-prof-name", "--cpu-prof-interval",
        "--trace-event-categories", "--trace-event-file-pattern", "--unhandled-rejections",
        "--experimental-default-type", "--experimental-specifier-resolution", "--input-type",
        "--experimental-policy", "--policy-integrity", "--max-old-space-size", "--max-semi-space-size"}
    indices = []
    index = 1
    while index < len(command):
        value = command[index].replace("_", "-")
        if (not value.startswith("-") or value in ("--", "-")
                or value.split("=", 1)[0] in ("--eval", "--print")
                or value.startswith(("-e", "-p"))):
            break
        indices.append(index)
        index += 2 if value in values else 1
    return indices


def tool_job(args, name, config, digest):
    argv = args.argv[1:] if args.argv and args.argv[0] == "--" else args.argv
    if args.name == "node" and not any(argv[index - 1] == "--test" for index in node_options([args.executable, *argv])):
        os.execv(args.executable, [args.executable, *argv])
    kind = "exclusive"
    if args.name == "graphify":
        kind = "graph"
    elif args.name in ("vitest", "node"):
        kind = "test"
    elif args.name in ("playwright", "chrome-devtools-axi"):
        kind = "browser"
    queries = {"npm": ("view", "info", "ls", "list", "outdated", "help"),
        "pnpm": ("view", "info", "ls", "list", "outdated", "help"),
        "yarn": ("info", "list", "outdated", "help")}
    if argv and (argv[0] in ("--help", "--version", "-h") or
            args.name == "graphify" and argv[0] in ("query", "stats") or
            argv[0] in queries.get(args.name, ()) or
            args.name in ("npm", "pnpm") and argv == ["version"]):
        os.execv(args.executable, [args.executable, *argv])
    if args.name == "npx" and any(v.split("@", 1)[0] == "chrome-devtools-mcp" for v in argv):
        # MCP's stdio transport keeps PATH but may strip lease variables.
        # Recover a verified ancestor browser reservation, else queue a
        # browser lease.
        try:
            inherited = rpc(config, digest, op="inherit-browser", controller=identity(os.getpid()))
        except Refusal as error:
            if str(error) != "invalid request nonce":
                raise
            inherited = {"token": None}
        if inherited["token"]:
            os.environ.update(FM_RESOURCE_LEASE=inherited["token"], FM_RESOURCE_CONFIG=name,
                FM_TASK_ID=inherited["task"])
            restore_browser_environment(config, inherited["token"], inherited["manifest"], os.environ)
        kind = "browser"
    args.argv = [args.executable, *argv]
    args.resource_class, args.memory_mib = kind, None
    args.manifest, args.wait_seconds, args.priority = None, 0, False
    args.task = os.environ.get("FM_TASK_ID", "ad-hoc")
    return run_job(args, name, config, digest)


def package_test_runner(command):
    """Resolve simple package scripts without executing or changing the project."""
    name = Path(command[0]).name
    if name not in ("npm", "pnpm", "yarn") or len(command) < 2:
        return None
    directory = Path.cwd()
    selectors = []
    script = None
    script_index = None
    running = False
    multiple = False
    directory_options = {"npm": ("--prefix", "-C"), "pnpm": ("--dir", "-C"), "yarn": ("--cwd",)}
    workspace_options = {"npm": ("--workspace", "-w"), "pnpm": ("--filter", "-F"), "yarn": ()}
    value_options = {"--loglevel", "--userconfig", "--globalconfig", "--registry", "--cache",
        "--script-shell", "--location", "--logs-dir", "--fetch-retries", "--fetch-timeout",
        "--tag", "--access", "--otp", "--node-options", "--heading", "--before", "--proxy",
        "--https-proxy", "--cafile", "--cert", "--key", "--scope", "--auth-type",
        "--reg", "-L", "--enjoy-by", "-m", "--message", "-c", "--call"}
    index = 1
    while index < len(command):
        token = command[index]
        if token == "--":
            break
        option, equals, operand = token.partition("=")
        if option in (*directory_options[name], *workspace_options[name]) or name == "yarn" and token == "workspace" and script is None:
            if not equals:
                index += 1
                if index >= len(command):
                    raise Refusal("package selection needs an operand")
                operand = command[index]
            if option in directory_options[name]:
                directory = Path.cwd() / operand
            else:
                selectors.append(operand)
        elif name == "npm" and option in value_options:
            if not equals:
                index += 1
                if index >= len(command):
                    raise Refusal("package option needs an operand")
        elif name == "npm" and option in ("--workspaces", "--include-workspace-root", "--ws"):
            multiple = True
        elif script is None and not token.startswith("-"):
            if not running and token in ("run", "run-script"):
                running = True
            elif running or token == "test":
                script = token
                script_index = index
            else:
                return None
        if script is not None and name != "npm":
            break
        index += 1
    if script is None:
        return None
    if multiple:
        raise Refusal("package worker limits require a single selected package")
    package = next((parent / "package.json" for parent in (directory, *directory.parents)
        if (parent / "package.json").is_file()), None)
    if package is None:
        return None
    try:
        value = json.loads(package.read_text())
        if selectors:
            if len(selectors) != 1:
                raise Refusal("package worker limits require a single selected package")
            selector = selectors[0]
            patterns = value.get("workspaces", [])
            if isinstance(patterns, dict):
                patterns = patterns.get("packages", [])
            candidates = {path.parent for pattern in patterns for path in package.parent.glob(pattern + "/package.json")}
            selected_path = package.parent / selector
            matches = [path for path in candidates if selector == json.loads((path / "package.json").read_text()).get("name")
                or path.resolve() == selected_path.resolve()]
            if len(matches) != 1:
                raise Refusal("package worker limits cannot resolve a single workspace")
            value = json.loads((matches[0] / "package.json").read_text())
        text = value.get("scripts", {}).get(script, "")
        lexer = shlex.shlex(text, posix=True, punctuation_chars=True)
        lexer.whitespace_split = True
        argv = list(lexer)
    except (OSError, ValueError, AttributeError, TypeError):
        if selectors:
            raise Refusal("package worker limits cannot resolve a single workspace")
        return None
    mentions_runner = any(
        Path(token).name == "playwright" and argv[index + 1:index + 2] == ["test"]
        or Path(token).name == "node" and any(argv[index + offset] == "--test" for offset in node_options(argv[index:]))
        for index, token in enumerate(argv))
    if not mentions_runner:
        return "other"
    while argv and "=" in argv[0] and not argv[0].startswith("-"):
        argv.pop(0)
    if argv[:1] == ["npx"]:
        argv.pop(0)
    runner = Path(argv[0]).name if argv else ""
    simple = runner == "playwright" and argv[1:2] == ["test"] or runner == "node" and any(argv[index] == "--test" for index in node_options(argv))
    if not simple or "\n" in text or any(token and all(c in "();<>|&" for c in token) for token in argv) or "--" in argv:
        raise Refusal("package test script needs a simple runner command for worker limits")
    if runner == "playwright" and command[script_index + 1:].count("--") > (1 if name == "npm" else 0):
        raise Refusal("package test script needs a simple runner command for worker limits")
    return runner


def caps(command, kind, portable, config_name, config, workers=None):
    workers = max(1, workers) if workers is not None else (1 if portable else 2)
    env = os.environ.copy()
    env.update({"GRAPHIFY_MAX_WORKERS": str(workers),
        "FM_RESOURCE_CPU_WORKERS": str(workers), "FM_RESOURCE_BROWSER_WORKERS": "1",
        "VITEST_MAX_WORKERS": str(workers), "VITEST_MAX_THREADS": str(workers),
        "VITEST_MAX_FORKS": str(workers), "VITEST_MIN_WORKERS": "1",
        "VITEST_MIN_THREADS": "1", "VITEST_MIN_FORKS": "1"})
    name = Path(command[0]).name
    result = command[:]
    package_runner = package_test_runner(command)
    if package_runner:
        if package_runner in ("node", "playwright"):
            executable = shutil.which("node")
            if not executable:
                raise Refusal("package test script requires a Node executable on PATH")
            key = hashlib.sha256(json.dumps([str(Path(config_name).resolve()), executable]).encode()).hexdigest()
            shims = private_dir(Path(config["stateDirectory"]) / "node-adapters" / key)
            write_command_adapter(shims / "node", "node", executable, config_name)
            env["PATH"] = str(shims) + os.pathsep + env.get("PATH", os.defpath)
        if package_runner == "playwright":
            if name == "npm" and "--" not in result[2:]:
                result += ["--"]
            result += ["--workers=1"]
    elif name == "vitest":
        result += [f"--maxWorkers={workers}"]
    elif name == "playwright" and len(command) > 1 and command[1] == "test":
        result += ["--workers=1"]
    elif name in ("npx", "npm", "pnpm", "yarn", "bun") and "playwright" in result and "test" in result:
        result += ["--workers=1"]
    elif name in ("npx", "npm", "pnpm", "yarn", "bun") and "vitest" in result:
        result += [f"--maxWorkers={workers}"]
    elif name == "node":
        indices = node_options(command)
        test_index = next((index for index in indices if command[index] == "--test"), None)
        if test_index is not None:
            explicit = False
            for index in indices:
                value = result[index].replace("_", "-")
                if value.startswith("--test-concurrency="):
                    explicit = True
                    try:
                        if not 0 < int(value.split("=", 1)[1]) <= workers:
                            result[index] = f"--test-concurrency={workers}"
                    except ValueError:
                        pass
                elif value == "--test-concurrency" and index + 1 < len(result):
                    explicit = True
                    try:
                        if not 0 < int(result[index + 1]) <= workers:
                            result[index + 1] = str(workers)
                    except ValueError:
                        pass
            if not explicit:
                result.insert(test_index + 1, f"--test-concurrency={workers}")
    elif name == "nix-build" or name in ("nix", "darwin-rebuild", "nixos-rebuild") and any(v in command for v in ("build", "switch", "test")):
        result += ["--max-jobs", "1", "--cores", "2"]
    return result, env


def browser_environment(config, token, env):
    directory = private_dir(private_dir(Path(config["stateDirectory"]) / "browser-jobs") / token)
    profile = private_dir(directory / "profile")
    with socket.socket() as port_probe, socket.socket() as bridge_probe:
        port_probe.bind(("127.0.0.1", 0))
        server_port = port_probe.getsockname()[1]
        bridge_probe.bind(("127.0.0.1", 0))
        bridge_port = bridge_probe.getsockname()[1]
    session = "fm-resource-" + token
    revision = subprocess.run(["git", "rev-parse", "HEAD"], capture_output=True, text=True).stdout.strip()
    manifest = {"schemaVersion": 1, "lease": token,
        "boot": boot_id(), "worktree": str(Path.cwd().resolve()), "commit": revision,
        "profile": str(profile), "serverPort": server_port, "bridgePort": bridge_port,
        "session": session, "reuseServer": False}
    atomic_json(directory / "manifest.json", manifest)
    restore_browser_environment(config, token, manifest, env)


def restore_browser_environment(config, token, manifest, env):
    env.update(FM_RESOURCE_BROWSER_PROFILE=manifest["profile"], FM_RESOURCE_SERVER_PORT=str(manifest["serverPort"]),
        FM_RESOURCE_BROWSER_MANIFEST=str(Path(config["stateDirectory"]) / "browser-jobs" / token / "manifest.json"),
        FM_RESOURCE_REUSE_SERVER="0", CHROME_DEVTOOLS_AXI_SESSION=manifest["session"],
        CHROME_DEVTOOLS_AXI_PORT=str(manifest["bridgePort"]),
        CHROME_DEVTOOLS_AXI_USER_DATA_DIR=manifest["profile"], CHROME_DEVTOOLS_AXI_AUTO_CONNECT="0")
    env.pop("CHROME_DEVTOOLS_AXI_BROWSER_URL", None)
    env.pop("CHROME_DEVTOOLS_AXI_WS_HEADERS", None)


def gaming_flag():
    home = Path(os.environ.get("FM_HOME") or os.environ.get("FM_ROOT_OVERRIDE") or HERE.parent)
    return Path(os.environ.get("FM_STATE_OVERRIDE") or home / "state") / ".gaming"


def gaming_lock(deadline=None, interrupted=lambda: False):
    """Prospective home admission, independent of the optional host policy.

    Recheck the flag while queued: removing it restores normal admission even
    while the current holder runs. Never unlink the shared lock inode.
    """
    flag = gaming_flag()
    if not flag.exists():
        return None
    lock = flag.parent / ".heavy-job.lock"
    inherited = [os.environ.get("FM_RESOURCE_GAMING_FD", "")]
    # Existing `flock LOCK command` wrappers pass their locked descriptor to
    # the command without our environment marker. Reuse that same open file
    # description instead of waiting for our own ancestor to release it.
    try:
        inherited.extend(os.listdir("/dev/fd"))
    except OSError:
        pass
    for candidate in inherited:
        try:
            fd = int(candidate)
            if os.path.samestat(os.fstat(fd), lock.stat()):
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                return os.dup(fd)
        except (OSError, ValueError):
            pass
    fd = os.open(lock, os.O_CREAT | os.O_RDWR, 0o600)
    announced = False
    try:
        while flag.exists():
            if interrupted() or deadline is not None and time.monotonic() >= deadline:
                break
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                return fd
            except BlockingIOError:
                if not announced:
                    print("fm-resource-run: waiting for gaming heavy-job lock", file=sys.stderr, flush=True)
                    announced = True
                time.sleep(0.1)
    except BaseException:
        os.close(fd)
        raise
    os.close(fd)
    return None


def gaming_run(command):
    command = command[1:] if command and command[0] == "--" else command
    if not command:
        raise Refusal("gaming-run requires an argv after --")
    fd = gaming_lock()
    if fd is not None:
        os.set_inheritable(fd, True)
        os.environ["FM_RESOURCE_GAMING_FD"] = str(fd)
    os.execvpe(command[0], command, os.environ)


def run_job(args, config_name, config, digest):
    command = args.argv
    if command and command[0] == "--":
        command = command[1:]
    if not command:
        raise Refusal("run requires an argv after --")
    inherited = os.environ.get("FM_RESOURCE_LEASE")
    if (args.resource_class == "browser" and
            (Path(command[0]).name == "chrome-devtools-axi" or getattr(args, "name", None) == "chrome-devtools-axi") and
            not (inherited and os.environ.get("FM_RESOURCE_BROWSER_PROFILE"))):
        raise Refusal("lease a composite browser/server script, not a short persistent-browser CLI request")
    if args.manifest:
        validate_manifest(args.manifest, command, args.task)
    kind = args.resource_class
    if args.priority and kind == "worker":
        raise Refusal("priority applies only to compute classes")
    memory = args.memory_mib
    if memory is None and config.get("policyMode", "shadow") == "shadow":
        memory = CLASSES[kind]  # Also understood by owners predating level policy.
    owner = identity(os.getpid())
    parent = os.getppid()
    if inherited and kind != "worker":
        result = rpc(config, digest, wait=lambda: True, op="inherit", token=inherited, controller=owner, memoryMiB=memory, **{"class": kind})
        command, env = caps(command, kind, os.environ.get("FM_RESOURCE_PORTABLE") == "1", config_name, config, result.get("cpuWorkers"))
        if kind == "browser" and not env.get("FM_RESOURCE_BROWSER_PROFILE"):
            browser_environment(config, inherited, env)
        os.execvpe(command[0], command, env)
    token = uuid.uuid4().hex
    child = None
    released = False
    interrupted = False
    terminal = sys.stdin.fileno() if sys.stdin.isatty() else None
    foreground = os.tcgetpgrp(terminal) if terminal is not None else None
    if foreground != os.getpgrp():
        terminal = None

    def interrupt(_sig, _frame):
        nonlocal interrupted
        interrupted = True
    signal.signal(signal.SIGTERM, interrupt)
    signal.signal(signal.SIGINT, interrupt)
    deadline = time.monotonic() + args.wait_seconds if args.wait_seconds else None
    queuing = True

    def request(**values):
        return rpc(config, digest, wait=lambda: not interrupted and
            not (queuing and deadline and time.monotonic() >= deadline), **values)

    gaming_fd = None
    try:
        if kind != "worker":
            gaming_fd = gaming_lock(deadline, lambda: interrupted)
        while True:
            if interrupted or deadline and time.monotonic() >= deadline:
                if not interrupted:
                    print("fm-resource-run: held: queue deadline reached; retry later", file=sys.stderr)
                return 130 if interrupted else 75
            result = request(op="acquire", token=token, controller=owner, parent=parent,
                priority=args.priority, **{"class": kind, "memoryMiB": memory, "task": args.task})
            if result["state"] == "queued" and result.get("waitProtocol") == 1:
                try:
                    result = request(op="wait", token=token, controller=owner)
                except AdmissionWaitDisconnected:
                    time.sleep(2)
                    continue
            if interrupted or deadline and time.monotonic() >= deadline:
                raise InterruptedError("budget wait cancelled")
            if result["state"] == "leased":
                if kind != "worker" and gaming_fd is None and gaming_flag().exists():
                    request(op="release", token=token)
                    gaming_fd = gaming_lock(deadline, lambda: interrupted)
                    continue
                break
            time.sleep(2)
        queuing = False
        state = request(op="status")
        portable = state.get("portable", True)
        command, env = caps(command, kind, portable, config_name, config, result.get("cpuWorkers"))
        env.update(FM_RESOURCE_CONFIG=config_name, FM_RESOURCE_PORTABLE="1" if portable else "0")
        if gaming_fd is not None:
            env["FM_RESOURCE_GAMING_FD"] = str(gaming_fd)
        if kind == "browser":
            browser_environment(config, token, env)
        if kind != "worker":
            env["FM_RESOURCE_LEASE"] = token
        else:
            env.pop("FM_RESOURCE_LEASE", None)
        # A child cannot execute user code until its process group identity is
        # durable. SIGKILL in this window closes the pipe and the barrier exits.
        read_fd, write_fd = os.pipe()
        try:
            child = subprocess.Popen([sys.executable, str(Path(__file__).resolve()), "_barrier", str(read_fd), *command],
                pass_fds=(read_fd,) + ((gaming_fd,) if gaming_fd is not None else ()), start_new_session=terminal is None,
                preexec_fn=os.setpgrp if terminal is not None else None, env=env)
            os.close(read_fd)
            read_fd = -1
            group = identity(child.pid)
            request(op="bind", token=token, group=group)
            if terminal is not None:
                signal.signal(signal.SIGTTOU, signal.SIG_IGN)
                os.tcsetpgrp(terminal, child.pid)
                signal.signal(signal.SIGINT, signal.SIG_IGN)
            if interrupted:
                raise InterruptedError("budget wait cancelled")
            os.write(write_fd, b"go\n")
        finally:
            os.close(write_fd)
            if read_fd != -1:
                os.close(read_fd)
        while True:
            child.poll()  # Reap an exited leader while its children drain.
            try:
                if interrupted:
                    rpc(config, digest, wait=lambda: True, op="cancel", token=token)
                rpc(config, digest, wait=lambda: True, op="heartbeat", token=token)
            except Refusal as error:
                if "no longer active" in str(error):
                    released = True
                    break
                raise
            time.sleep(float(os.environ.get("FM_RESOURCE_TEST_HEARTBEAT_INTERVAL", "2")))
        returncode = child.wait()
        return 128 - returncode if returncode < 0 else returncode
    except InterruptedError:
        if not interrupted:
            print("fm-resource-run: held: queue deadline reached; retry later", file=sys.stderr)
        return 130 if interrupted else 75
    finally:
        if gaming_fd is not None:
            os.close(gaming_fd)
        if terminal is not None and child is not None:
            signal.signal(signal.SIGTTOU, signal.SIG_IGN)
            if os.tcgetpgrp(terminal) == child.pid:
                os.tcsetpgrp(terminal, foreground)
        if not released:
            try:
                if child:
                    rpc(config, digest, op="cancel", token=token)
                else:
                    rpc(config, digest, op="cancel-queued", token=token)
                    rpc(config, digest, op="release", token=token)
            except (OSError, Refusal, ValueError):
                # A stopped owner retains the ledger; no unverified cleanup.
                pass


def check_directory(path):
    directory = Path(path)
    if not directory.is_absolute() or not directory.is_dir() or directory.is_symlink():
        raise Refusal("check state directory must be an existing absolute non-symlink directory")
    return directory


def register_check(args, config_name):
    directory = check_directory(args.directory)
    check = directory / "host-budget.check.sh"
    command = [sys.executable, str(Path(__file__).resolve()), "--config", config_name,
        "transitions", "--cursor", str(directory / ".host-budget-cursor")]
    with os.fdopen(os.open(check, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o700), "w") as stream:
        stream.write("#!/bin/sh\nexec " + shlex.join(command) + "\n")
    check.chmod(0o700)
    subprocess.run(["/bin/bash", str(HERE / "fm-check-register.sh"), "host-budget"],
        env=dict(os.environ, FM_STATE_OVERRIDE=str(directory)), check=True)


def transitions(args, config):
    cursor = Path(args.cursor)
    check_directory(cursor.parent)
    with os.fdopen(os.open(str(cursor) + ".lock", os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600), "a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if args.start_at_end and (cursor.exists() or cursor.is_symlink()):
            raise Refusal("start-at-end requires a new cursor; preserve the existing cursor before replacing it")
        position = json.loads(cursor.read_text()) if cursor.exists() else 0
        path = Path(config["stateDirectory"]) / "transitions.jsonl"
        if args.start_at_end and not path.exists():
            atomic_json(cursor, 0)
            return
        with path.open("rb") as stream:
            stream.seek(position)
            for line in stream:
                if not line.endswith(b"\n"):
                    break
                if not args.start_at_end:
                    record = json.loads(line)
                    held = record.get("heldSeconds", 0)
                    if (record["event"] in ("host-budget-stuck", "host-budget-long-held") or
                            (record["event"] == "host-budget-transition" and
                             type(held) in (int, float) and held > HOLD_ALERT_SECONDS)):
                        stamp = record.get("timestamp")
                        duration = f"held={int(held)}s: " if record["event"] == "host-budget-transition" else ""
                        print((str(stamp) + " " if stamp else "") + record["event"] + ": " + duration + record["reason"], flush=True)
                position += len(line)
        atomic_json(cursor, position)


def install_owner(args, config_name, config, digest):
    """Cooperative online handoff, or installation under an empty offline lock.

    A legacy running owner cannot be made atomic by observing its ledger from
    outside. Never signal it or unlink its socket. Wait for an offline empty
    ledger, or for a protocol-capable owner to accept the serialized handoff.
    """
    destination = private_dir(args.destination)
    source = Path(__file__).resolve()
    content = source.read_bytes()
    announced = None
    while True:
        root = private_dir(config["stateDirectory"])
        lock_path = root / "owner.lock"
        if lock_path.is_symlink():
            raise Refusal("symlink in owner lock")
        with lock_path.open("a+") as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                try:
                    result = rpc(config, digest, op="upgrade", source=str(source),
                                 sha256=hashlib.sha256(content).hexdigest(),
                                 destination=str(destination), configPath=config_name)
                    if result.get("state") == "accepted":
                        print("Owner accepted installation; headroom policy activates on handoff with live leases and queued clients preserved.")
                        return 0
                    reason = result.get("reason", "owner has not accepted installation")
                except (Refusal, OSError, ValueError) as error:
                    reason = f"running owner cannot safely hand off: {error}; waiting for an offline empty ledger"
            else:
                ledger_path = root / "ledger.json"
                if ledger_path.is_symlink():
                    raise Refusal("symlink in recovery ledger")
                data = json.loads(ledger_path.read_text()) if ledger_path.exists() else {
                    "schemaVersion": 1, "leases": {}, "queue": [], "events": [], "emergency": None}
                if data.get("schemaVersion") != 1:
                    raise Refusal("unknown recovery ledger schema")
                if data["leases"] or data["queue"]:
                    reason = "offline ledger still contains leases or queued clients; no installation performed"
                else:
                    desired = dict(config, policyMode="on", fullLevelEnabled=True)
                    if desired.get("telemetrySource") != "linux" and not desired.get("externalHeavyProcesses"):
                        desired.pop("maxHeavyJobs", None)
                    # All writes happen while no owner can acquire the lifetime
                    # lock. Keep emergency evidence and event history intact.
                    atomic_program(destination / "fm_resource.py", content)
                    atomic_program(destination / "fm-resource-run", (HERE / "fm-resource-run").read_bytes())
                    data.update(configPolicy=desired, configDigest=config_digest(desired), compatibleConfigDigests=[digest])
                    data["pendingConfigWrite"] = config_name
                    atomic_json(ledger_path, data)
                    atomic_json(config_name, desired)
                    data.pop("pendingConfigWrite")
                    atomic_json(ledger_path, data)
                    print("Installed with empty ledger under owner lock; configured headroom policy. The service manager may start the owner.")
                    return 0
        if reason != announced:
            print("fm-resource-install: " + reason, file=sys.stderr, flush=True)
            announced = reason
        if not args.wait:
            return 75
        time.sleep(2)
        config_name, config, digest = load_config(config_name)


def parser():
    p = argparse.ArgumentParser(description="One per-user atomic host budget. No auto-start or unlimited fallback.",
        epilog="Config schemaVersion=1: absolute stateDirectory (0700), socketPath (private directory); telemetrySource=monitor (default) requires absolute monitorPath using dotfiles mac-workload schema 1. telemetrySource=linux requires Linux and policyMode=on, reads /proc/loadavg and MemAvailable/MemTotal from /proc/meminfo directly, and needs no monitorPath. Linux uses headroom only: no thermal, battery, lid or swap policy; missing/invalid kernel readings hold new admissions, and the explicit emergency latch still cancels owned compute. Linux recovers one level per 30s starting at Stop, reaching Full when enabled. memoryMiB=10240 (legacy aggregate and individual reservation limit), maxResidentWorkers=12, recoverySeconds=120 (legacy dwell), graceSeconds=5. maxHeavyJobs is an optional positive emergency cap, omitted by default. externalHeavyProcesses is an optional list of unique exact process basenames on Linux (for example [Runner.Worker]); each live non-zombie PID with matching /proc/PID/comm, across users visible through /proc, consumes one heavy slot in addition to managed leases when policyMode=on. Descendants are not counted unless their own names match. External processes are observed at ticks and admission boundaries, never adopted, signalled, reniced or limited. In on mode exclusive admissions also wait for them. Already running work is not preempted if external jobs start later; this is admission control, not a hard host concurrency limit. Status externalHeavyProcesses exposes matching PID/name/start observations and availableHeavySlots subtracts them in on mode. policyMode=shadow|on defaults to shadow; fullLevelEnabled is boolean, defaults to true, and false limits enabled admission to one. Shadow preserves legacy decisions and logs proposed levels each tick in policy.jsonl. With monitor telemetry, On admits by headroom: more than one heavy job needs nominal thermal and AC without battery discharge; fair thermal or battery admits at most one, warning memory admits small classes only, serious heat stops, critical/emergency heat cancels and latches. Battery below 30% stops and below 15% or closed lid on battery cancels. Swap growth >=256 MiB/60s stops admission. Free memory minus candidate reservation and the unresident part of reservations admitted or increased within 60s must remain >=30% of physical RAM. Beside other heavy work (a heavy lease or external heavy process), max(load1, non-idle leased CPU workers) plus candidate workers must be <= cores minus 2; with none running, any finite load1 admits the next heavy job that memory allows, because resident sessions inflate load1 and must never leave heavy capacity idle. Exclusive jobs run without other heavy jobs; at most one new heavy admission every 30s. A heavy lease below 2% CPU for 10 minutes stops reserving CPU and emits one possibly-hung alert; its memory and process ownership remain. Recovery uses 240s heat, 60s memory, 30s missing/source dwell per level; AC wattage alone does not reset it. Reservations use the task's own recorded RSS peak for that class plus 25%, rounded to 64 MiB, otherwise the class default; one task's peak never raises another task's reservation. Status includes headroom, clocked summary, reservationsMiB (class defaults) and taskReservationsMiB; availableHeavySlots=null means no count ceiling, not unlimited resources. Capacity increases can carry live leases; mode changes also allow resident-only leases with an empty queue and no capacity decrease. Other decreases require empty queue and ledger. Emergency evidence survives. install --help owns cooperative upgrade and activation. All homes must select the same config via --config or FM_RESOURCE_CONFIG; default ~/.config/firstmate/host-budget.json. Ledger and 30-minute metrics ring are private atomic JSON; metrics flush every 30s, transitions append to transitions.jsonl. register-check --directory STATE requires an existing home state directory and registers a host-budget check; transitions --cursor PATH relays alarms and holds over ten minutes once per cursor; --start-at-end initializes without replay. Missing/stale input holds compute. Read-only commands need no lease. Unknown local validation/Nix work uses exclusive. Nested compute inherits/atomically upgrades one lease; worker leases cover resident CLI memory only. prepare writes a task-owned manifest and PATH adapters; direct interpreter/absolute executable launches must use run explicitly. No no-mistakes daemon or backend lifecycle is managed here.")
    p.add_argument("--config")
    sub = p.add_subparsers(dest="action", required=True)
    q = sub.add_parser("install", help="install by atomic owner handoff or an empty offline ledger; never signal a legacy owner",
        description="Installs into the private destination. Live owners must implement the upgrade protocol and every lease/queued client must advertise restartProtocol=1. The owner preserves its socket and ledger lock across exec, then immediately enables policyMode=on with live leases and queued clients preserved. maxHeavyJobs is preserved for Linux telemetry or external-heavy-process policies; otherwise installation removes the legacy emergency cap. Legacy running owners are refused even if a status snapshot is empty. Offline installation requires an empty ledger under its lifetime lock. No lease is killed or forgotten. --wait retries every 2s; stopping the installer does not cancel work. The installer does not start launchd or signal any service.")
    q.add_argument("--destination", default=str(Path.home() / "Library/Application Support/firstmate-host-budget/bin"))
    q.add_argument("--wait", action="store_true")
    q = sub.add_parser("gaming-run", help="run with the home gaming gate only; no host policy required",
        description="While STATE/.gaming exists, serialize new heavy stages with STATE/.heavy-job.lock. STATE is FM_STATE_OVERRIDE, else FM_HOME/state, FM_ROOT_OVERRIDE/state, or the installation's state directory. Queued stages recheck the flag; removal restores normal capacity. Existing work is not interrupted. Never delete the lock file. Nested stages inherit the lock. Worker residency is not heavy compute.")
    q.add_argument("argv", nargs=argparse.REMAINDER)
    sub.add_parser("serve", help="foreground single owner; operator may supervise it with launchd")
    sub.add_parser("status", help="compact JSON status, including queue and last cause")
    q = sub.add_parser("register-check", help="register the transition wake check in an explicit home state directory")
    q.add_argument("--directory", required=True)
    q = sub.add_parser("transitions", help="print stuck/long-held alarms and holds over ten minutes; advance a private byte cursor")
    q.add_argument("--cursor", required=True)
    q.add_argument("--start-at-end", action="store_true", help="initialize a new cursor after all complete log lines, emitting nothing; refuses an existing cursor")
    q = sub.add_parser("prepare", help="write a private restore manifest and command adapters")
    q.add_argument("--directory", required=True)
    q.add_argument("--worktree", required=True)
    q.add_argument("--task", required=True)
    q.add_argument("--account-label", required=True)
    q.add_argument("--account-env", action="append", default=[], help="selected harness config axis KEY=PATH; empty PATH requires the default account")
    q.add_argument("argv", nargs=argparse.REMAINDER)
    q = sub.add_parser("tool", help=argparse.SUPPRESS)
    q.add_argument("--name", required=True)
    q.add_argument("--executable", required=True)
    q.add_argument("argv", nargs=argparse.REMAINDER)
    for action in ("emergency", "clear-emergency"):
        q = sub.add_parser(action)
        q.add_argument("--evidence", required=True, help="inspection/cause note; never credentials")
    q = sub.add_parser("run", help="lease a bounded process group; descendants retain reservation after parent exit",
        description="Queue holds and delayed replies wait indefinitely by default. A delayed reply writes a held notice to non-terminal stderr, or to the private host-budget.log when stderr is a terminal; logging failure does not interrupt the wait. Missing/refusing/disconnected owner sockets retry the same idempotent request for up to 120s; unsafe sockets and explicit policy refusals stop compute. SIGINT/SIGTERM cancels the wait; --wait-seconds bounds queue admission only. Queued clients wait on an owner notification socket; owners predating this protocol retain the 2s acquisition retry. The owner keeps its ordinary 2s safety reconciliation, and queued disconnects do not release reservations. Start each heavy or Nix job as its own top-level run with its class (Nix and unknown local validation use --class exclusive) and let it wait in the queue. Do not start heavy work nested inside another compute lease: a nested run only upgrades the lease it inherits, and an upgrade that cannot be admitted at once (class held by admission policy, exclusive beside other heavy leases, or not enough headroom) is refused rather than queued.")
    q.add_argument("--class", dest="resource_class", choices=CLASSES, default="exclusive",
        help="fallback reservation MiB: test=1024, build=3072, browser=2048, graph=512, exclusive=4096, worker=512")
    q.add_argument("--memory-mib", type=int, help="explicit planning reservation, at least this task's measured minimum (the class default without history); otherwise the owner uses that minimum")
    q.add_argument("--task", default=os.environ.get("FM_TASK_ID", "ad-hoc"))
    q.add_argument("--manifest")
    q.add_argument("--wait-seconds", type=float, default=0, help="queue deadline; exit 75 on expiry, 0 waits indefinitely")
    q.add_argument("--priority", action="store_true",
        help="compute classes only, for merge-gating check jobs: the owner considers queued priority requests first (FIFO among them). While one waits, non-priority compute stays queued and a worker lease stays queued if its reservation would leave that request short of memory, unless the request exceeds memoryMiB or its class is outside the current level. Every limit and gate still applies; running leases are never preempted")
    q.add_argument("argv", nargs=argparse.REMAINDER)
    return p


def main():
    if len(sys.argv) > 1 and sys.argv[1] == "_barrier":
        with os.fdopen(int(sys.argv[2]), "rb") as gate:
            if gate.readline() != b"go\n":
                return 125
        os.execvpe(sys.argv[3], sys.argv[3:], os.environ)
    args = parser().parse_args()
    if args.action == "gaming-run":
        return gaming_run(args.argv)
    name, config, digest = load_config(args.config)
    if args.action == "install":
        return install_owner(args, name, config, digest)
    if args.action == "register-check":
        register_check(args, name)
        return 0
    if args.action == "transitions":
        transitions(args, config)
        return 0
    if args.action == "prepare":
        prepare(args, name)
        return 0
    if args.action == "tool":
        return tool_job(args, name, config, digest)
    if args.action == "serve":
        serve(config, digest)
        return 0
    if args.action == "run":
        return run_job(args, name, config, digest)
    result = rpc(config, digest, op=args.action, **({"evidence": args.evidence} if hasattr(args, "evidence") else {}))
    print(json.dumps(result, indent=2))
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (Refusal, OSError, ValueError, subprocess.SubprocessError) as exc:
        print(f"fm-resource-run: {exc}", file=sys.stderr)
        sys.exit(75)
