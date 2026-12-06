#!/usr/bin/env python3
"""Executable and socket behavior, power-log recovery, and policy tests with mocked readings."""
import copy
import datetime
import fcntl
import importlib.util
import json
import os
import pty
import select
import shlex
import shutil
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time
import types
import unittest
from unittest import mock
import uuid

ROOT = Path(__file__).resolve().parents[1]
CLI = str(ROOT / "bin/fm-resource-run")
spec = importlib.util.spec_from_file_location("resource", ROOT / "bin/fm_resource.py")
resource = importlib.util.module_from_spec(spec)
spec.loader.exec_module(resource)
SAMPLE = {"schemaVersion": 1, "instanceUUID": "fixture-instance", "lifecycle": "running",
    "unavailable": [], "thermalState": "nominal", "lowPowerModeEnabled": False,
    "lidClosed": False, "memory": {"pressure": "normal", "swapUsedBytes": 0, "freePercent": 80},
    "power": {"source": "battery", "adapterWatts": None, "batteryPercent": 80, "isCharging": False},
    "policy": {"schemaVersion": 1, "maxHeavyJobs": 1, "batteryAdmissionPercent": 30,
               "batteryCancellationPercent": 15, "staleAfterSeconds": 10}}


def wait_for(predicate, seconds=12):
    until = time.monotonic() + seconds
    while time.monotonic() < until:
        value = predicate()
        if value:
            return value
        time.sleep(0.05)
    raise AssertionError("bounded condition wait expired")


class GamingTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="fm-gaming-")
        self.root = Path(self.temp.name).resolve()
        self.state = self.root / "state"
        self.state.mkdir()
        self.flag = self.state / ".gaming"
        self.env = dict(os.environ, HOME=str(self.root), FM_HOME=str(self.root))
        for key in ("FM_RESOURCE_CONFIG", "FM_RESOURCE_LEASE", "FM_RESOURCE_STAGE_ENTRY",
                    "FM_RESOURCE_GAMING_FD", "FM_STATE_OVERRIDE"):
            self.env.pop(key, None)
        self.children = []

    def tearDown(self):
        for index, child in enumerate(self.children):
            (self.root / f"release-{index}").touch()
        self.flag.unlink(missing_ok=True)
        for child in self.children:
            try:
                child.communicate(timeout=12)
            except subprocess.TimeoutExpired:
                child.kill()
                child.communicate()
        self.temp.cleanup()

    def stage(self, nested=False, kind="exclusive", inherited_fd=None):
        index = len(self.children)
        marker = self.root / f"started-{index}"
        release = self.root / f"release-{index}"
        code = f'touch {shlex.quote(str(marker))}; while [ ! -e {shlex.quote(str(release))} ]; do sleep 0.1; done'
        command = [str(ROOT / "bin/fm-resource-stage.sh"), "--class", kind, "--"]
        if nested:
            command += [CLI, "gaming-run", "--"]
        child = subprocess.Popen(command + ["/bin/sh", "-c", code], env=self.env,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            pass_fds=() if inherited_fd is None else (inherited_fd,))
        self.children.append(child)
        return child, marker, release

    def queued(self, child, marker):
        self.assertTrue(select.select([child.stderr], [], [], 12)[0], "stage did not queue")
        self.assertIn("waiting for gaming heavy-job lock", child.stderr.readline())
        self.assertFalse(marker.exists())
        self.assertIsNone(child.poll())

    def test_flag_serializes_and_completion_admits_next_stage(self):
        self.flag.touch()
        first, started, release = self.stage()
        wait_for(started.exists)
        second, started_second, _ = self.stage()
        self.queued(second, started_second)
        release.touch()
        self.assertEqual(first.wait(timeout=12), 0)
        wait_for(started_second.exists)

    def test_absent_flag_preserves_parallel_capacity(self):
        first, started, _ = self.stage()
        wait_for(started.exists)
        _, started_second, _ = self.stage()
        wait_for(started_second.exists)
        self.assertIsNone(first.poll())
        self.assertFalse((self.state / ".heavy-job.lock").exists())

    def test_removing_flag_releases_all_waiters_while_holder_runs(self):
        self.flag.touch()
        first, started, _ = self.stage()
        wait_for(started.exists)
        markers = []
        for _ in range(2):
            child, marker, _ = self.stage()
            self.queued(child, marker)
            markers.append(marker)
        self.flag.unlink()
        for marker in markers:
            wait_for(marker.exists)
        self.assertIsNone(first.poll())

    def test_nested_stage_reuses_lock_and_preserves_exit_status(self):
        self.flag.touch()
        first, started, release = self.stage(nested=True)
        wait_for(started.exists)
        second, marker, _ = self.stage()
        self.queued(second, marker)
        release.touch()
        self.assertEqual(first.wait(timeout=12), 0)
        wait_for(marker.exists)
        self.flag.unlink()
        result = subprocess.run([CLI, "gaming-run", "--", "/bin/sh", "-c", "exit 23"], env=self.env)
        self.assertEqual(result.returncode, 23)

    def test_worker_residency_does_not_wait(self):
        self.flag.touch()
        _, started, _ = self.stage()
        wait_for(started.exists)
        _, worker_started, _ = self.stage(kind="worker")
        wait_for(worker_started.exists)

    def test_existing_shared_lock_and_state_override_are_respected(self):
        alternate = self.root / "alternate-state"
        alternate.mkdir()
        self.env["FM_STATE_OVERRIDE"] = str(alternate)
        (alternate / ".gaming").touch()
        with (alternate / ".heavy-job.lock").open("w") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            child, marker, _ = self.stage()
            self.queued(child, marker)
        wait_for(marker.exists)

    def test_inherited_external_lock_does_not_wait_on_its_parent(self):
        self.flag.touch()
        with (self.state / ".heavy-job.lock").open("w") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            first, started, release = self.stage(inherited_fd=lock.fileno())
            wait_for(started.exists)
            second, marker, _ = self.stage()
            self.queued(second, marker)
            release.touch()
            self.assertEqual(first.wait(timeout=12), 0)
            self.assertFalse(marker.exists(), "outer lock must still protect the stage")
        wait_for(marker.exists)


class ResourceTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="fm-res-", dir="/tmp")
        self.root = Path(self.temp.name).resolve()
        self.config = {"schemaVersion": 1, "stateDirectory": str(self.root / "state"),
            "socketPath": str(self.root / "socket" / "owner"), "monitorPath": str(self.root / "monitor.json"),
            "graceSeconds": 1}
        self.write("config.json", self.config)
        self.write("input.json", SAMPLE)
        self.write("wall-epoch", time.time() - time.monotonic())
        (self.root / "clock").write_text("0")
        self.log = open(self.root / "owner.log", "w+")
        self.children = []
        self.publisher = subprocess.Popen([sys.executable, str(ROOT / "tests/fixtures/resource-owner.py"),
            str(ROOT / "bin/fm_resource.py"), str(self.root), "--publish"], stdout=self.log, stderr=self.log)
        self.addCleanup(self.stop_publisher)
        self.start()
        wait_for(lambda: self.status()["reason"].startswith("recovery hysteresis"))
        (self.root / "clock").write_text("121")
        wait_for(lambda: self.status()["reason"] == "ready")

    def write(self, name, value):
        path = self.root / name
        tmp = path.with_suffix(".write")
        tmp.write_text(json.dumps(value))
        os.replace(tmp, path)

    def start(self):
        self.server = subprocess.Popen([sys.executable, str(ROOT / "tests/fixtures/resource-owner.py"),
            str(ROOT / "bin/fm_resource.py"), str(self.root)], stdout=self.log, stderr=self.log)
        wait_for(lambda: Path(self.config["socketPath"]).exists() or self.server.poll() is not None)
        if self.server.poll() is not None:
            self.log.seek(0)
            self.fail(self.log.read())

    def stop(self, sig=signal.SIGTERM):
        if self.server.poll() is None:
            self.server.send_signal(sig)
            self.server.wait(timeout=5)

    def stop_publisher(self):
        if self.publisher.poll() is None:
            self.publisher.terminate()
        self.publisher.wait(timeout=5)

    def tearDown(self):
        (self.root / "release-response").touch()
        for child in self.children:
            if child.poll() is None:
                child.terminate()
        for child in self.children:
            try:
                child.wait(timeout=5)
            except subprocess.TimeoutExpired:
                child.kill()
                child.wait()
            for stream in (child.stdout, child.stderr):
                if stream is not None:
                    stream.close()
        self.stop()
        self.stop_publisher()
        self.log.close()
        self.temp.cleanup()

    def call(self, *argv, **kwargs):
        return subprocess.run([CLI, "--config", str(self.root / "config.json"), *argv],
            text=True, capture_output=True, timeout=15, **kwargs)

    def status(self):
        try:
            return resource.rpc(self.config, resource.load_config(str(self.root / "config.json"))[2], op="status")
        except (OSError, ValueError, resource.Refusal):
            return {"reason": "not ready"}

    def job(self, code, kind="test", wait=0, env=None, priority=False):
        child = subprocess.Popen([CLI, "--config", str(self.root / "config.json"), "run",
            "--class", kind, "--wait-seconds", str(wait), *(["--priority"] if priority else []),
            "--", "/bin/sh", "-c", code],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env)
        self.children.append(child)
        return child

    def request(self, op, **values):
        return resource.rpc(self.config, resource.load_config(str(self.root / "config.json"))[2],
            op=op, **values)

    def acquire(self, kind, memory=None, controller=None, task="fixture", parent=None):
        token = uuid.uuid4().hex
        result = self.request("acquire", token=token, controller=controller or resource.identity(os.getpid()),
            parent=parent or (os.getpid() if controller else os.getppid()),
            **{"class": kind, "memoryMiB": memory or resource.CLASSES[kind], "task": task})
        return token, result["state"]

    def poll_transitions(self):
        result = self.call("transitions", "--cursor", str(self.root / "cursor"))
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout.splitlines()

    def test_power_hold_survives_slow_reply_and_three_builds_resume(self):
        sample = copy.deepcopy(SAMPLE)
        sample["power"]["batteryPercent"] = 29
        self.write("input.json", sample)
        wait_for(lambda: self.status()["reason"] == "battery below 30% admission reserve")
        (self.root / "delay-response").write_text("acquire")
        env = dict(os.environ, FM_RESOURCE_TEST_WAIT_SOCKET_TIMEOUT="0.2")
        jobs = [self.job(f"echo build-{n}", kind="build", env=env) for n in range(3)]
        wait_for((self.root / "response-waiting").exists)
        # Each notice confirms the socket timeout elapsed without a queue deadline.
        for job in jobs:
            self.assertTrue(select.select([job.stderr], [], [], 8)[0], "missing delayed-reply notice")
            self.assertIn("budget response delayed", job.stderr.readline())
        self.assertTrue(all(job.poll() is None for job in jobs),
                        "a power-held build exited on the socket deadline: " +
                        "; ".join(job.stderr.read() for job in jobs if job.poll() is not None))
        (self.root / "release-response").touch()
        wait_for(lambda: len(self.status().get("queue", [])) == 3 or any(job.poll() is not None for job in jobs))
        self.assertTrue(all(job.poll() is None for job in jobs),
                        "; ".join(job.stderr.read() for job in jobs if job.poll() is not None))
        sample["power"].update(source="ac", adapterWatts=65, isCharging=True, batteryPercent=31)
        self.write("input.json", sample)
        wait_for(lambda: self.status()["reason"].startswith("recovery hysteresis"))
        (self.root / "clock").write_text("300")
        for n, job in enumerate(jobs):
            out, err = job.communicate(timeout=30)
            self.assertEqual(job.returncode, 0, err)
            self.assertEqual(out.strip(), f"build-{n}")
            self.assertNotIn("timed out", err)

    def test_slow_worker_heartbeat_does_not_cancel_resident_agent(self):
        marker = self.root / "agent-running"
        release = self.root / "agent-finish"
        job = self.job(f"touch {marker}; while [ ! -e {release} ]; do sleep 0.1; done", kind="worker",
            env=dict(os.environ, FM_RESOURCE_TEST_WAIT_SOCKET_TIMEOUT="0.2"))
        wait_for(marker.exists)
        (self.root / "delay-response").write_text("heartbeat")
        wait_for((self.root / "response-waiting").exists)
        self.assertTrue(select.select([job.stderr], [], [], 8)[0], "missing delayed-reply notice")
        self.assertIn("budget response delayed", job.stderr.readline())
        self.assertIsNone(job.poll(), "resident agent wrapper exited on a delayed heartbeat")
        (self.root / "release-response").touch()
        wait_for(lambda: len(self.status().get("leases", {})) == 1)
        self.assertIsNone(job.poll())
        release.touch()
        _, err = job.communicate(timeout=15)
        self.assertEqual(job.returncode, 0, err)
        self.assertNotIn("timed out", err)

    def test_delayed_acquire_notice_never_reaches_terminal(self):
        # TOOL-124: a held client's diagnostics must not corrupt the agent's
        # terminal. A real PTY catches stderr writes as well as /dev/tty writes.
        marker = self.root / "command-ran"
        (self.root / "delay-response").write_text("acquire")
        pid, master = pty.fork()
        if pid == 0:
            os.environ["FM_RESOURCE_TEST_WAIT_SOCKET_TIMEOUT"] = "0.2"
            os.execv(sys.executable, [sys.executable, str(ROOT / "bin/fm_resource.py"),
                "--config", str(self.root / "config.json"), "run", "--class", "test",
                "--", "/usr/bin/touch", str(marker)])
        try:
            wait_for((self.root / "response-waiting").exists)
            # The log notice confirms the socket deadline passed while the
            # owner still holds its acknowledgement.
            log = self.root / "state/host-budget.log"
            wait_for(lambda: log.exists() and "held: budget response delayed; continuing to wait"
                     in log.read_text())
            readable = select.select([master], [], [], 0)[0]
            output = os.read(master, 65536) if readable else b""
            self.assertEqual(output, b"", "held client wrote to its terminal")
            self.assertFalse(marker.exists())
            self.assertIn("held: budget response delayed; continuing to wait",
                          (self.root / "state/host-budget.log").read_text())
            (self.root / "release-response").touch()

            def exited():
                result = os.waitpid(pid, os.WNOHANG)
                return result if result[0] else None

            _, status = wait_for(exited)
            pid = None
            self.assertEqual(os.waitstatus_to_exitcode(status), 0)
            self.assertTrue(marker.exists())
        finally:
            (self.root / "release-response").touch()
            if pid is not None:
                os.kill(pid, signal.SIGKILL)
                os.waitpid(pid, 0)
            os.close(master)

    def test_slow_bind_acknowledgement_starts_command_once(self):
        marker = self.root / "executions"
        (self.root / "delay-response").write_text("bind")
        job = self.job(f"echo ran >> {marker}", wait=1)
        wait_for((self.root / "response-waiting").exists)
        self.assertTrue(select.select([job.stderr], [], [], 8)[0], "missing delayed-reply notice")
        self.assertIn("budget response delayed", job.stderr.readline())
        self.assertIsNone(job.poll(), "bind acknowledgement timeout killed a reserved command")
        self.assertFalse(marker.exists(), "barrier ran before durable bind acknowledgement")
        (self.root / "release-response").touch()
        _, err = job.communicate(timeout=15)
        self.assertEqual(job.returncode, 0, err)
        self.assertEqual(marker.read_text(), "ran\n")

    def test_interrupted_wrapper_retains_capacity_until_sigterm_ignoring_child_dies(self):
        self.stop()
        self.config["graceSeconds"] = 30
        self.write("config.json", self.config)
        (self.root / "state/ledger.json").unlink()
        self.start()
        wait_for(lambda: self.status()["reason"].startswith("recovery hysteresis"))
        clock = 300
        (self.root / "clock").write_text(str(clock))
        wait_for(lambda: self.status()["reason"] == "ready")
        for op, sig in (("cancel", signal.SIGINT), ("heartbeat", signal.SIGTERM)):
            with self.subTest(op=op, signal=sig):
                (self.root / "release-response").unlink(missing_ok=True)
                (self.root / "response-waiting").unlink(missing_ok=True)
                started = self.root / f"started-{op}"
                next_started = self.root / f"next-started-{op}"
                code = ("import os, signal, time; from pathlib import Path; "
                    "signal.signal(signal.SIGTERM, signal.SIG_IGN); "
                    f"Path({str(started)!r}).write_text(str(os.getpid())); time.sleep(60)")
                job = self.job("exec " + shlex.join([sys.executable, "-c", code]), kind="build")
                child_pid = int(wait_for(lambda: started.exists() and started.read_text()))
                try:
                    (self.root / "delay-response").write_text(op)
                    if op == "heartbeat":
                        wait_for((self.root / "response-waiting").exists)
                    job.send_signal(sig)
                    wait_for((self.root / "response-waiting").exists)
                    self.assertTrue(select.select([job.stderr], [], [], 8)[0], "missing delayed-reply notice")
                    self.assertIn("budget response delayed", job.stderr.readline())
                    self.assertIsNone(job.poll(), "interruption abandoned the running child")
                    (self.root / "release-response").touch()
                    wait_for(lambda: any("cancelAt" in lease for lease in self.status().get("leases", {}).values()))
                    next_job = self.job(f"touch {next_started}", kind="build")
                    wait_for(lambda: self.status().get("queue"))
                    self.assertIsNone(job.poll())
                    self.assertEqual(len(self.status()["leases"]), 1)
                    os.kill(child_pid, 0)
                    self.assertFalse(next_started.exists(), "capacity was reused before the child stopped")
                    clock += 100
                    (self.root / "clock").write_text(str(clock))
                    _, err = job.communicate(timeout=15)
                    self.assertEqual(job.returncode, 137, err)
                    with self.assertRaises(ProcessLookupError):
                        os.kill(child_pid, 0)
                    _, err = next_job.communicate(timeout=15)
                    self.assertEqual(next_job.returncode, 0, err)
                    self.assertTrue(next_started.exists())
                    self.assertFalse(self.status()["leases"])
                finally:
                    try:
                        os.killpg(child_pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass

    def test_interrupt_during_delayed_acquire_never_starts_command(self):
        marker = self.root / "must-not-run"
        (self.root / "delay-response").write_text("acquire")
        job = self.job(f"touch {marker}")
        wait_for((self.root / "response-waiting").exists)
        job.send_signal(signal.SIGINT)
        (self.root / "release-response").touch()
        _, err = job.communicate(timeout=15)
        self.assertEqual(job.returncode, 130, err)
        self.assertFalse(marker.exists())
        wait_for(lambda: not self.status().get("leases") and not self.status().get("queue"))

    def test_interrupt_after_timeout_before_successful_reply_never_starts_command(self):
        env = dict(os.environ, FM_RESOURCE_TEST_WAIT_SOCKET_TIMEOUT="0.2")
        for op in ("acquire", "status", "bind"):
            with self.subTest(op=op):
                (self.root / "release-response").unlink(missing_ok=True)
                (self.root / "response-waiting").unlink(missing_ok=True)
                marker = self.root / f"must-not-run-{op}"
                (self.root / "delay-response").write_text(op)
                job = self.job(f"touch {marker}", env=env)
                wait_for((self.root / "response-waiting").exists)
                self.assertTrue(select.select([job.stderr], [], [], 8)[0], "missing delayed-reply notice")
                self.assertIn("budget response delayed", job.stderr.readline())
                self.assertIsNone(job.poll())
                job.send_signal(signal.SIGINT)
                (self.root / "release-response").touch()
                _, err = job.communicate(timeout=15)
                self.assertEqual(job.returncode, 130, err)
                self.assertFalse(marker.exists())
                wait_for(lambda: not self.status().get("leases") and not self.status().get("queue"))

    def test_successful_acquire_reply_after_queue_deadline_never_starts_command(self):
        marker = self.root / "must-not-run"
        (self.root / "delay-response").write_text("acquire")
        job = self.job(f"touch {marker}", wait=0.1)
        wait_for((self.root / "response-waiting").exists)
        time.sleep(0.2)
        self.assertIsNone(job.poll())
        (self.root / "release-response").touch()
        _, err = job.communicate(timeout=15)
        self.assertEqual(job.returncode, 75, err)
        self.assertIn("held: queue deadline reached; retry later", err)
        self.assertFalse(marker.exists())
        wait_for(lambda: not self.status().get("leases") and not self.status().get("queue"))

    def test_interrupt_at_foreground_transfer_never_releases_command(self):
        marker = self.root / "must-not-run"
        launcher = self.root / "interrupt-at-transfer.py"
        launcher.write_text('''import os, runpy, signal, sys
real_set_foreground = os.tcsetpgrp
def set_foreground(fd, group):
    real_set_foreground(fd, group)
    if group != os.getpgrp():
        os.kill(os.getpid(), signal.SIGTERM)
os.tcsetpgrp = set_foreground
sys.argv = sys.argv[1:]
runpy.run_path(sys.argv[0], run_name="__main__")
''')
        pid, master = pty.fork()
        if pid == 0:
            os.execv(sys.executable, [sys.executable, str(launcher), str(ROOT / "bin/fm_resource.py"),
                "--config", str(self.root / "config.json"), "run", "--class", "test",
                "--", "/usr/bin/touch", str(marker)])
        try:
            def exited():
                result = os.waitpid(pid, os.WNOHANG)
                return result if result[0] else None
            _, status = wait_for(exited)
            pid = None
            self.assertEqual(os.waitstatus_to_exitcode(status), 130)
            self.assertFalse(marker.exists())
            wait_for(lambda: not self.status().get("leases") and not self.status().get("queue"))
        finally:
            if pid is not None:
                os.kill(pid, signal.SIGKILL)
                os.waitpid(pid, 0)
            os.close(master)

    def test_warning_admits_residents_but_not_compute_and_unknown_holds_residents(self):
        sample = copy.deepcopy(SAMPLE)
        sample["memory"]["pressure"] = "warning"
        self.write("input.json", sample)
        wait_for(lambda: "warning" in self.status()["reason"])
        token, state = self.acquire("worker")
        self.assertEqual(state, "leased")
        self.request("release", token=token)
        for kind in ("test", "build", "browser", "graph", "exclusive"):
            token, state = self.acquire(kind)
            self.assertEqual(state, "queued", kind)
            self.request("cancel-queued", token=token)
        for changed in ({"memory": {"pressure": "critical", "swapUsedBytes": 0}},
                {"memory": {"pressure": "unknown", "swapUsedBytes": 0}},
                {"_missing": True}, {"unavailable": ["power.source"]}, {"lidClosed": True}):
            with self.subTest(changed=changed):
                self.write("input.json", dict(copy.deepcopy(sample), **changed))
                wait_for(lambda: self.status()["reason"] != resource.MEMORY_WARNING)
                result = self.call("run", "--class", "worker", "--wait-seconds", "0.1", "--", "true")
                self.assertEqual(result.returncode, 75, result.stderr)

    def test_fair_thermal_recovers_after_memory_warning(self):
        # A busy Mac sits at fair; a non-thermal hold must not latch heavy work shut.
        sample = copy.deepcopy(SAMPLE)
        sample["thermalState"] = "fair"
        sample["memory"]["pressure"] = "warning"
        self.write("input.json", sample)
        wait_for(lambda: self.status()["reason"] == resource.MEMORY_WARNING)
        self.assertEqual(self.acquire("worker")[1], "leased")
        heavy, state = self.acquire("test")
        self.assertEqual(state, "queued")
        sample["memory"]["pressure"] = "normal"
        self.write("input.json", sample)
        wait_for(lambda: self.status()["reason"].startswith("recovery hysteresis: 120s"))
        self.assertEqual(self.acquire("worker")[1], "leased")
        self.assertIn(heavy, [q["token"] for q in self.status()["queue"]])
        clock = self.root / "clock"
        clock.write_text(str(int(clock.read_text()) + 121))
        wait_for(lambda: self.status()["reason"] == "ready")
        wait_for(lambda: heavy in self.status()["leases"])

    def test_owner_restart_recovers_under_fair_thermal(self):
        sample = copy.deepcopy(SAMPLE)
        sample["thermalState"] = "fair"
        self.write("input.json", sample)
        self.stop()
        self.start()
        wait_for(lambda: self.status()["reason"].startswith("recovery hysteresis: 120s"))
        clock = self.root / "clock"
        clock.write_text(str(int(clock.read_text()) + 121))
        wait_for(lambda: self.status()["reason"] == "ready")

    def test_unfittable_exclusive_does_not_block_workers_or_other_classes(self):
        self.assertEqual(self.acquire("worker", memory=6656)[1], "leased")
        exclusive, state = self.acquire("exclusive")
        self.assertEqual(state, "queued")
        self.assertEqual(self.acquire("worker")[1], "leased")
        self.assertEqual(self.acquire("graph")[1], "leased")
        self.assertEqual([q["token"] for q in self.status()["queue"]], [exclusive])
        before = self.status()["queue"][0]["waitedSeconds"]
        self.assertIsInstance(before, int)
        self.assertGreaterEqual(before, 0)
        clock = self.root / "clock"
        clock.write_text(str(int(clock.read_text()) + 73))
        after = self.status()["queue"][0]["waitedSeconds"]
        self.assertGreaterEqual(after, before + 73)

    def test_dead_controller_request_is_dropped_on_reconcile(self):
        self.assertEqual(self.acquire("exclusive")[1], "leased")
        controller = subprocess.Popen(["/bin/sleep", "30"])
        self.children.append(controller)
        token, state = self.acquire("exclusive", controller=resource.identity(controller.pid))
        self.assertEqual(state, "queued")
        controller.terminate()
        controller.wait(timeout=5)
        wait_for(lambda: token not in [q["token"] for q in self.status()["queue"]])
        self.assertNotIn(token, [q["token"] for q in self.status()["queue"]])

    def test_orphaned_controller_request_is_dropped_on_reconcile(self):
        self.assertEqual(self.acquire("exclusive")[1], "leased")
        controller = subprocess.Popen(["/bin/sleep", "30"])
        self.children.append(controller)
        owner = resource.identity(controller.pid)
        token, state = self.acquire("exclusive", controller=owner)
        self.assertEqual(state, "queued")
        # Some test hosts adopt orphans through a subreaper, so supply only the
        # parent-1 observation while retaining the real live kernel identity.
        (self.root / "orphan-controller").write_text(str(controller.pid))
        wait_for(lambda: token not in [q["token"] for q in self.status()["queue"]])
        self.assertNotIn(token, [q["token"] for q in self.status()["queue"]])
        self.assertIsNone(controller.poll())
        with self.assertRaisesRegex(resource.Refusal, "orphaned controller"):
            self.acquire("exclusive", controller=owner)
        self.assertFalse(self.status()["queue"])

    def test_controller_with_parent_one_at_enqueue_is_admitted_normally(self):
        holder, state = self.acquire("exclusive")
        self.assertEqual(state, "leased")
        controller = subprocess.Popen(["/bin/sleep", "30"])
        self.children.append(controller)
        owner = resource.identity(controller.pid)
        # A launchd-started controller observes parent 1 before it first queues.
        (self.root / "orphan-controller").write_text(str(controller.pid))
        token, state = self.acquire("exclusive", controller=owner, parent=1)
        self.assertEqual(state, "queued")
        self.assertIn(token, [q["token"] for q in self.status()["queue"]])
        self.request("release", token=holder)
        result = self.request("acquire", **self.status()["queue"][0])
        self.assertEqual(result["state"], "leased")
        self.assertIn(token, self.status()["leases"])

    def held_fixture(self, parent=42, kind="exclusive"):
        rows = {900001: {"start": "fixture-controller", "ppid": parent,
            "pgid": 900001, "rssKiB": 0},
            900002: {"start": "fixture-group", "ppid": 900001,
                "pgid": 900002, "rssKiB": 0}}
        self.write("process-table.json", rows)
        owner = {"boot": resource.boot_id(), "pid": 900001, "start": "fixture-controller"}
        token, state = self.acquire(kind, controller=owner, parent=parent, task="held-fixture")
        self.assertEqual(state, "leased")
        self.request("bind", token=token, group={"boot": resource.boot_id(),
            "pid": 900002, "start": "fixture-group"})
        directory = self.root / "state/browser-jobs" / token
        (directory / "profile").mkdir(parents=True, mode=0o700)
        directory.chmod(0o700)
        directory.parent.chmod(0o700)
        (directory / "manifest.json").write_text(json.dumps({"lease": token,
            "boot": resource.boot_id(), "profile": str(directory / "profile")}))
        return token, rows, directory

    def test_dead_controller_retains_surviving_group_and_browser_state(self):
        token, rows, directory = self.held_fixture()
        del rows[900001]
        self.write("process-table.json", rows)
        clock = self.root / "clock"
        clock.write_text(str(int(clock.read_text()) + 3))
        self.status()  # Wake the owner so its next loop runs the due tick.
        self.assertIn(token, self.status()["leases"])
        self.assertTrue(directory.exists())
        del rows[900002]
        self.write("process-table.json", rows)
        wait_for(lambda: token not in self.status()["leases"])
        self.assertNotIn(token, self.status()["leases"])
        self.assertFalse(directory.exists())
        self.assertEqual(self.status()["availableHeavySlots"], 1)

    def test_orphaned_controller_retains_surviving_group_and_browser_state(self):
        token, rows, directory = self.held_fixture()
        rows[900001]["ppid"] = 1
        self.write("process-table.json", rows)
        clock = self.root / "clock"
        clock.write_text(str(int(clock.read_text()) + 3))
        self.status()  # Wake the owner so its next loop runs the due tick.
        self.assertIn(token, self.status()["leases"])
        self.assertTrue(directory.exists())
        del rows[900002]
        self.write("process-table.json", rows)
        wait_for(lambda: token not in self.status()["leases"])
        self.assertNotIn(token, self.status()["leases"])
        self.assertFalse(directory.exists())
        self.assertEqual(self.status()["availableHeavySlots"], 1)

    def test_launchd_parented_controller_keeps_held_lease(self):
        token, _, directory = self.held_fixture(parent=1)
        self.assertIn(token, self.status()["leases"])
        self.stop()
        self.start()
        self.assertIn(token, self.status()["leases"])
        self.assertTrue(directory.exists())

    def test_long_held_exclusive_emits_one_wake_naming_holder(self):
        token, _, _ = self.held_fixture()
        self.assertFalse(any("host-budget-long-held" in line for line in self.poll_transitions()))
        (self.root / "clock").write_text(str(121 + resource.LONG_HELD_EXCLUSIVE_SECONDS + 1))
        wait_for(lambda: self.status()["leases"][token].get("longHeldNotified"))
        lines = [line for line in self.poll_transitions() if "host-budget-long-held" in line]
        self.assertEqual(len(lines), 1)
        for expected in (token, "pid=900001", "task=held-fixture", "class=exclusive"):
            self.assertIn(expected, lines[0])
        self.assertGreater(int(lines[0].split("held=")[1].split("s:")[0]),
            resource.LONG_HELD_EXCLUSIVE_SECONDS)
        self.status()
        self.stop()
        self.start()
        self.status()
        self.assertFalse(any("host-budget-long-held" in line for line in self.poll_transitions()))
        self.assertTrue(self.status()["leases"][token]["longHeldNotified"])

    def test_long_held_other_class_does_not_emit_exclusive_wake(self):
        token, _, _ = self.held_fixture(kind="browser")
        (self.root / "clock").write_text(str(121 + resource.LONG_HELD_EXCLUSIVE_SECONDS + 1))
        self.assertIn(token, self.status()["leases"])
        self.assertFalse(any("host-budget-long-held" in line for line in self.poll_transitions()))

    def test_legacy_queued_client_without_parent_survives_owner_restart(self):
        holder, state = self.acquire("exclusive")
        self.assertEqual(state, "leased")
        controller = subprocess.Popen(["/bin/sleep", "30"])
        self.children.append(controller)
        token = uuid.uuid4().hex
        legacy = {"token": token, "controller": resource.identity(controller.pid),
            "class": "exclusive", "memoryMiB": 4096, "task": "legacy"}
        self.assertEqual(self.request("acquire", **legacy)["state"], "queued")
        self.stop()
        # Model a ledger and a still-running client from before parent tracking.
        ledger = Path(self.config["stateDirectory"]) / "ledger.json"
        data = json.loads(ledger.read_text())
        for queued in data["queue"]:
            queued.pop("parent")
        ledger.write_text(json.dumps(data))
        self.start()
        self.assertEqual(self.request("acquire", **legacy)["state"], "queued")
        self.assertEqual(next(q for q in self.status()["queue"] if q["token"] == token)["parent"], os.getpid())
        self.request("release", token=holder)
        clock = self.root / "clock"
        clock.write_text(str(int(clock.read_text()) + 121))
        wait_for(lambda: self.status()["reason"] == "ready")
        self.assertEqual(self.request("acquire", **legacy)["state"], "leased")

    def test_closed_lid_on_stable_ac_admits_compute_and_workers(self):
        sample = copy.deepcopy(SAMPLE)
        sample["lidClosed"] = True
        sample["power"].update(source="ac", adapterWatts=60, batteryPercent=100)
        self.write("input.json", sample)
        wait_for(lambda: self.status().get("telemetry", {}).get("power") == sample["power"])
        wait_for(lambda: self.status()["reason"].startswith("recovery hysteresis"))
        (self.root / "clock").write_text("242")
        wait_for(lambda: self.status()["reason"] == "ready")
        self.assertFalse(self.status()["portable"])
        for kind in ("test", "worker"):
            result = self.call("run", "--class", kind, "--", "true")
            self.assertEqual(result.returncode, 0, result.stderr)

    def test_closed_lid_on_portable_power_holds_compute_and_workers(self):
        for source in ("battery", "ups", "ac"):
            with self.subTest(source=source):
                sample = copy.deepcopy(SAMPLE)
                sample["power"].update(source=source, adapterWatts=60 if source == "ac" else None)
                self.write("input.json", sample)
                wait_for(lambda: self.status().get("telemetry", {}).get("power") == sample["power"])
                # An open-lid observation establishes charge history before
                # testing draining AC as portable power.
                time.sleep(0.12)
                sample["lidClosed"] = True
                if source == "ac":
                    sample["power"]["batteryPercent"] = 79
                self.write("input.json", sample)
                wait_for(lambda: self.status()["reason"] == "portable lid is closed or unknown")
                self.assertTrue(self.status()["portable"])
                for kind in ("test", "worker"):
                    token, state = self.acquire(kind)
                    self.assertEqual(state, "queued")
                    self.request("cancel-queued", token=token)

    def test_unknown_lid_holds_even_on_ac(self):
        for source in ("ac", "battery"):
            for lid in (None, "unknown", "false", 0, 1, [], {}, "missing"):
                with self.subTest(source=source, lid=lid):
                    sample = copy.deepcopy(SAMPLE)
                    sample["instanceUUID"] = uuid.uuid4().hex
                    sample["power"].update(source=source, adapterWatts=60 if source == "ac" else None)
                    if lid == "missing":
                        sample.pop("lidClosed")
                    else:
                        sample["lidClosed"] = lid
                    self.write("input.json", sample)
                    wait_for(lambda: self.status().get("telemetry", {}).get("instanceUUID") == sample["instanceUUID"])
                    wait_for(lambda: self.status()["reason"] == "portable lid is closed or unknown")
                    for kind in ("test", "worker"):
                        token, state = self.acquire(kind)
                        self.assertEqual(state, "queued")
                        self.request("cancel-queued", token=token)

    def test_low_watt_ac_is_desk_power_unless_the_battery_drains(self):
        probe = ["--", "/bin/sh", "-c", 'printf %s "$FM_RESOURCE_PORTABLE"']
        sample = copy.deepcopy(SAMPLE)
        sample["power"].update(source="ac", adapterWatts=94, isCharging=True)
        self.write("input.json", sample)
        wait_for(lambda: self.status().get("telemetry", {}).get("power") == sample["power"])
        sample["power"]["batteryPercent"] = 79
        self.write("input.json", sample)
        wait_for(lambda: self.status().get("portable"))
        result = self.call("run", "--class", "worker", *probe)
        self.assertEqual((result.returncode, result.stdout), (0, "1"), result.stderr)
        clock = self.root / "clock"
        clock.write_text(str(int(clock.read_text()) + 121))
        wait_for(lambda: self.status()["reason"] == "ready")
        self.assertFalse(self.status()["portable"])
        result = self.call("run", "--class", "test", *probe)
        self.assertEqual((result.returncode, result.stdout), (0, "0"), result.stderr)

    def test_legacy_owner_status_without_portable_keeps_portable_caps(self):
        sample = copy.deepcopy(SAMPLE)
        sample["power"].update(source="ac", adapterWatts=140, isCharging=True)
        self.write("input.json", sample)
        wait_for(lambda: self.status().get("telemetry", {}).get("power") == sample["power"])
        clock = self.root / "clock"
        clock.write_text(str(int(clock.read_text()) + 121))
        wait_for(lambda: self.status()["reason"] == "ready")
        self.assertFalse(self.status()["portable"])
        (self.root / "legacy-owner").write_text("")
        self.assertNotIn("portable", self.status())
        result = self.call("run", "--class", "test", "--", "/bin/sh", "-c",
                           'printf "%s,%s" "$FM_RESOURCE_PORTABLE" "$FM_RESOURCE_CPU_WORKERS"')
        self.assertEqual((result.returncode, result.stdout), (0, "1,1"), result.stderr)

    def test_enabled_policy_caps_and_class_slots_through_socket(self):
        sample = copy.deepcopy(SAMPLE)
        sample["power"].update(source="ac", adapterWatts=94, isCharging=True)
        self.write("input.json", sample)
        self.stop()
        self.config.update(policyMode="on", fullLevelEnabled=True, maxHeavyJobs=2)
        self.write("config.json", self.config)
        self.start()
        wait_for(lambda: self.status().get("policy", {}).get("nextStepUp"))
        clock = self.root / "clock"
        for level in ("Reduced", "Normal", "Full"):
            clock.write_text(str(int(clock.read_text()) + 31))
            wait_for(lambda: self.status().get("policy", {}).get("level") == level)
        result = self.call("run", "--class", "test", "--", "/bin/sh", "-c",
                           'printf "%s,%s" "$FM_RESOURCE_CPU_WORKERS" "$FM_RESOURCE_BROWSER_WORKERS"')
        self.assertEqual((result.returncode, result.stdout), (0, "4,1"), result.stderr)
        clock.write_text(str(int(clock.read_text()) + 31))
        wait_for(lambda: not self.status()["leases"])
        self.assertEqual(self.acquire("build")[1], "leased")
        self.assertEqual(self.acquire("exclusive")[1], "queued")
        clock.write_text(str(int(clock.read_text()) + 31))
        wait_for(lambda: self.status()["policy"]["level"] == "Full")
        self.assertEqual(self.acquire("graph")[1], "leased")
        sample["memory"]["pressure"] = "warning"
        self.write("input.json", sample)
        wait_for(lambda: self.status().get("policy", {}).get("level") == "Reduced")
        self.assertEqual(self.acquire("worker")[1], "leased")
        self.assertEqual(self.acquire("test")[1], "queued")

    def test_nested_whole_mac_upgrade_beside_running_job_exits_with_requeue_message(self):
        # End to end: a build stage starts Nix-class work nested inside its
        # lease while another heavy job runs. The nested command is refused at
        # once with a re-queue instruction, and the outer stage keeps running.
        sample = copy.deepcopy(SAMPLE)
        sample["power"].update(source="ac", adapterWatts=94, isCharging=True)
        self.write("input.json", sample)
        self.stop()
        self.config.update(policyMode="on", fullLevelEnabled=True, maxHeavyJobs=2)
        self.write("config.json", self.config)
        self.start()
        wait_for(lambda: self.status().get("policy", {}).get("nextStepUp"))
        clock = self.root / "clock"
        for level in ("Reduced", "Normal", "Full"):
            clock.write_text(str(int(clock.read_text()) + 31))
            wait_for(lambda: self.status().get("policy", {}).get("level") == level)
        other, state = self.acquire("browser")
        self.assertEqual(state, "leased")
        clock.write_text(str(int(clock.read_text()) + 31))
        nested = f"{CLI} --config {self.root / 'config.json'} run --class exclusive -- /bin/echo UNSAFE"
        job = self.job(f"{nested}; echo outer-rc=$?", kind="build")
        out, err = job.communicate(timeout=15)
        self.assertEqual(job.returncode, 0, err)
        self.assertIn("outer-rc=75", out)
        self.assertNotIn("UNSAFE", out)
        self.assertIn("nested exclusive upgrade refused, not queued: exclusive work runs alone and "
                      "1 other heavy lease is running", err)
        self.assertIn("re-run that work as its own top-level `fm-resource-run run --class exclusive` job", err)
        self.assertEqual(list(self.status()["leases"]), [other])
        self.assertFalse(self.status()["queue"])

    def test_client_survives_missing_and_refusing_socket_with_same_lease(self):
        marker = self.root / "finished"
        job = self.job(f'while [ ! -e {marker} ]; do sleep 0.1; done; echo survived')
        lease = wait_for(lambda: next((l for l in self.status().get("leases", {}).values()
                                      if l.get("group")), None))
        for sig in (signal.SIGTERM, signal.SIGKILL):
            self.stop(sig)
            time.sleep(2.2)  # Cross a heartbeat while owner is absent.
            self.assertIsNone(job.poll())
            self.start()
            recovered = wait_for(lambda: self.status().get("leases", {}).get(lease["token"]))
            self.assertEqual(recovered["group"], lease["group"])
        marker.touch()
        output, errors = job.communicate(timeout=12)
        self.assertEqual((job.returncode, output.strip()), (0, "survived"), errors)

    def test_restart_replays_persisted_bind_without_starting_command_twice(self):
        started = self.root / "started"
        finished = self.root / "finished"
        (self.root / "drop-response").write_text("bind")
        job = self.job(f'echo started >> {started}; while [ ! -e {finished} ]; do sleep 0.1; done')
        wait_for(lambda: self.server.poll() is not None)
        self.assertFalse(started.exists())
        before = json.loads((self.root / "state/ledger.json").read_text())["leases"]
        self.assertEqual(len(before), 1)
        self.start()
        wait_for(started.exists)
        after = self.status()["leases"]
        self.assertEqual(set(before), set(after))
        token = next(iter(before))
        self.assertEqual(before[token]["group"], after[token]["group"])
        finished.touch()
        job.communicate(timeout=12)
        self.assertEqual(job.returncode, 0)
        self.assertEqual(started.read_text().splitlines(), ["started"])

    def test_priority_check_job_starts_before_earlier_queued_job(self):
        marker = self.root / "finish"
        order = self.root / "order"
        holder = self.job(f'while [ ! -e {marker} ]; do sleep 0.1; done')
        held = wait_for(lambda: next((l for l in self.status().get("leases", {}).values()
                                     if l.get("group")), None))
        plain = self.job(f'echo plain >> {order}')
        wait_for(lambda: len(self.status().get("queue", [])) == 1)
        check = self.job(f'echo priority >> {order}', priority=True)
        queue = wait_for(lambda: len(self.status().get("queue", [])) == 2 and self.status()["queue"])
        self.assertEqual([q["priority"] for q in queue], [False, True])
        current = self.status()["leases"][held["token"]]
        # Heartbeats and owner samples can advance while the jobs queue, and
        # the holder's short-lived sleep children change its member list.
        volatile = {"heartbeat", "idleSince", "idleCPU", "peakMiB", "quarantined", "members"}
        for lease in (held, current):
            self.assertIn(held["group"], lease["members"])
        self.assertEqual({k: v for k, v in current.items() if k not in volatile},
                         {k: v for k, v in held.items() if k not in volatile})
        marker.touch()
        for child in (holder, check, plain):
            child.communicate(timeout=12)
            self.assertEqual(child.returncode, 0)
        self.assertEqual(order.read_text().splitlines(), ["priority", "plain"])

    def test_worker_class_cannot_request_priority(self):
        result = self.call("run", "--class", "worker", "--priority", "--", "/usr/bin/true")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("priority applies only to compute classes", result.stderr)
        self.assertFalse(self.status().get("queue"))

    def test_install_exec_preserves_socket_lock_and_live_lease_then_activates(self):
        marker = self.root / "finish"
        job = self.job(f'while [ ! -e {marker} ]; do sleep 0.1; done')
        lease = wait_for(lambda: next((l for l in self.status().get("leases", {}).values()
                                      if l.get("group")), None))
        queued_marker = self.root / "second-started"
        second = self.job(f'touch {queued_marker}; while [ ! -e {marker} ]; do sleep 0.1; done')
        wait_for(lambda: len(self.status().get("queue", [])) == 1)
        sample = copy.deepcopy(SAMPLE)
        sample["power"].update(source="ac", adapterWatts=94, isCharging=True)
        self.write("input.json", sample)
        wait_for(lambda: self.status().get("telemetry", {}).get("power") == sample["power"])
        owner_pid = self.server.pid
        inode = Path(self.config["socketPath"]).stat().st_ino
        result = self.call("install", "--destination", str(self.root / "installed"))
        self.assertEqual(result.returncode, 0, result.stderr)
        wait_for(lambda: (self.root / "installed/fm_resource.py").exists())
        wait_for(lambda: json.loads((self.root / "config.json").read_text()).get("policyMode") == "on")
        self.assertEqual(self.server.pid, owner_pid)
        self.assertIsNone(self.server.poll())
        self.assertEqual(Path(self.config["socketPath"]).stat().st_ino, inode)
        self.assertEqual(self.status()["leases"][lease["token"]]["group"], lease["group"])
        with (self.root / "state/owner.lock").open("a+") as lock:
            with self.assertRaises(BlockingIOError):
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        self.assertFalse(self.status().get("pendingPolicy"))
        clock = self.root / "clock"
        for level in ("Reduced", "Normal", "Full"):
            wait_for(lambda: self.status().get("policy", {}).get("nextStepUp"))
            clock.write_text(str(int(clock.read_text()) + 31))
            wait_for(lambda: self.status().get("policy", {}).get("level") == level)
        wait_for(queued_marker.exists)
        self.assertIsNone(job.poll())
        self.assertIsNone(second.poll())
        marker.touch()
        second.communicate(timeout=12)
        self.assertEqual(second.returncode, 0)
        job.communicate(timeout=12)
        self.assertEqual(job.returncode, 0)
        wait_for(lambda: json.loads((self.root / "config.json").read_text()).get("policyMode") == "on")
        self.assertNotIn("maxHeavyJobs", json.loads((self.root / "config.json").read_text()))

    def test_installer_refuses_legacy_owner_and_legacy_live_clients(self):
        (self.root / "legacy-upgrade").touch()
        token, _ = self.acquire("worker")
        before = (self.root / "config.json").read_bytes()
        for legacy in (True, False):
            if not legacy:
                (self.root / "legacy-upgrade").unlink()
            result = self.call("install", "--destination", str(self.root / "installed"))
            self.assertEqual(result.returncode, 75, result.stderr)
            self.assertFalse((self.root / "installed/fm_resource.py").exists())
            self.assertEqual((self.root / "config.json").read_bytes(), before)
            self.assertIn(token, self.status()["leases"])
        installer = subprocess.Popen([str(ROOT / "bin/fm-resource-install"), "--config",
            str(self.root / "config.json"), "--destination", str(self.root / "installed"), "--wait"],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        self.children.append(installer)
        self.assertTrue(select.select([installer.stderr], [], [], 12)[0], "installer did not report waiting")
        self.assertIn("fm-resource-install:", installer.stderr.readline())
        self.assertIsNone(installer.poll())
        self.assertFalse((self.root / "installed/fm_resource.py").exists())
        self.request("release", token=token)
        _, errors = installer.communicate(timeout=12)
        self.assertEqual(installer.returncode, 0, errors)
        wait_for(lambda: json.loads((self.root / "config.json").read_text()).get("policyMode") == "on")

    def ten_waiting_clients(self):
        sample = copy.deepcopy(SAMPLE)
        sample["power"]["batteryPercent"] = 29
        self.write("input.json", sample)
        wait_for(lambda: self.status()["reason"] == "battery below 30% admission reserve")
        jobs = [self.job("true") for _ in range(10)]
        wait_for(lambda: len(self.status().get("queue", [])) == 10)
        return jobs

    def assert_waiting_owner_cpu(self, jobs):
        # Telemetry is published by a separate process, as it is in production.
        # Count the entire owner process, including any future worker threads.
        before = resource.process_table([self.server.pid])[self.server.pid]["cpuSeconds"]
        started = time.monotonic()
        time.sleep(10)
        after = resource.process_table([self.server.pid])[self.server.pid]["cpuSeconds"]
        percent = 100 * (after - before) / (time.monotonic() - started)
        label = "slow waiter" if (self.root / "slow-waiter").exists() else "ten waiting clients"
        print(f"owner CPU with {label}: {percent:.2f}%", flush=True)
        self.assertIsNone(self.server.poll())
        self.assertTrue(all(job.poll() is None for job in jobs))
        self.assertEqual(len(self.status().get("queue", [])), 10)
        self.assertLess(percent, 2, "owner waiting CPU must stay below 2%")

    def test_ten_waiting_clients_keep_owner_cpu_below_two_percent(self):
        self.assert_waiting_owner_cpu(self.ten_waiting_clients())

    def test_waiting_owner_cpu_assertion_catches_slow_waiter(self):
        jobs = self.ten_waiting_clients()
        (self.root / "slow-waiter").touch()
        with self.assertRaisesRegex(AssertionError, "owner waiting CPU must stay below 2%"):
            self.assert_waiting_owner_cpu(jobs)

    def wait_socket(self, token):
        connection = resource.socket.socket(resource.socket.AF_UNIX)
        self.addCleanup(connection.close)
        connection.settimeout(12)
        connection.connect(self.config["socketPath"])
        connection.sendall(json.dumps(dict(op="wait", token=token, controller=resource.identity(os.getpid()),
            configDigest=resource.load_config(str(self.root / "config.json"))[2])).encode() + b"\n")
        return connection

    def test_wait_subscription_admits_without_blocking_other_requests(self):
        holder, _ = self.acquire("exclusive")
        token, state = self.acquire("test")
        self.assertEqual(state, "queued")
        connection = self.wait_socket(token)
        self.assertFalse(select.select([connection], [], [], 2.2)[0])
        self.assertIn(token, [q["token"] for q in self.status()["queue"]])
        self.request("release", token=holder)
        self.assertEqual(json.loads(connection.recv(65536))["state"], "leased")
        self.assertEqual(self.request("wait", token=token,
            controller=resource.identity(os.getpid()))["state"], "leased")

    def test_wait_subscription_disconnect_retains_queue_and_cancel_notifies(self):
        self.acquire("exclusive")
        token, _ = self.acquire("test")
        connection = self.wait_socket(token)
        self.assertFalse(select.select([connection], [], [], 0.2)[0])
        connection.close()
        self.assertIn(token, [q["token"] for q in self.status()["queue"]])
        connection = self.wait_socket(token)
        self.assertFalse(select.select([connection], [], [], 0.2)[0])
        self.request("cancel-queued", token=token)
        result = json.loads(connection.recv(65536))
        self.assertFalse(result["ok"])
        self.assertIn("no longer active", result["error"])

    def test_wait_subscription_rejects_another_controller(self):
        self.acquire("exclusive")
        controller = subprocess.Popen(["/bin/sleep", "30"])
        self.children.append(controller)
        token, _ = self.acquire("test", controller=resource.identity(controller.pid))
        with self.assertRaisesRegex(resource.Refusal, "another controller"):
            self.request("wait", token=token, controller=resource.identity(os.getpid()))
        self.assertIn(token, [q["token"] for q in self.status()["queue"]])

    def check_waiting_client_restart(self):
        try:
            holder, _ = self.acquire("exclusive")
            job = self.job("printf admitted")
            token = wait_for(lambda: next((q["token"] for q in self.status().get("queue", [])), None))
            self.stop()
            self.start()
            self.assertIn(token, [q["token"] for q in self.status()["queue"]])
            # Restart recovery still uses the normal policy dwell.
            wait_for(lambda: self.status()["reason"].startswith("recovery hysteresis"))
            clock = self.root / "clock"
            self.write("clock", int(clock.read_text()) + 121)
            wait_for(lambda: self.status()["reason"] == "ready")
            self.request("release", token=holder)
            stdout, stderr = job.communicate(timeout=12)
            self.assertEqual(job.returncode, 0, stderr)
            self.assertEqual(stdout, "admitted")
            wait_for(lambda: not self.status().get("leases"))
        except (AssertionError, subprocess.TimeoutExpired):
            print("restart failure status:", json.dumps(self.status()), flush=True)
            print("restart owner log:", (self.root / "owner.log").read_text(), flush=True)
            raise

    def test_waiting_client_recovers_after_owner_restart(self):
        self.check_waiting_client_restart()

    def test_legacy_waiting_client_recovers_after_owner_restart(self):
        (self.root / "legacy-wait").touch()
        self.check_waiting_client_restart()

    def test_long_queued_request_emits_one_wake_naming_the_holder(self):
        self.job("sleep 30", kind="exclusive")
        lease = wait_for(lambda: next((l for l in self.status().get("leases", {}).values() if l.get("group")), None))
        token, state = self.acquire("test", task="waiting-task")
        self.assertEqual(state, "queued")
        self.assertFalse(any("host-budget-stuck" in line for line in self.poll_transitions()))
        (self.root / "clock").write_text("722")
        lines = wait_for(lambda: [line for line in self.poll_transitions() if "host-budget-stuck" in line])
        self.assertEqual(len(lines), 1)
        for expected in (token, "waiting-task", "class=test", f"pid={lease['group']['pid']}", f"task={lease['task']}"):
            self.assertIn(expected, lines[0])
        self.assertGreater(int(lines[0].split("waited=")[1].split("s:")[0]), 600)
        self.assertIn("stuckNotified", next(q for q in self.status()["queue"] if q["token"] == token))
        self.stop()
        self.start()
        # The request marker survives recovery and repeated admission attempts.
        self.acquire("worker")
        self.assertFalse(any("host-budget-stuck" in line for line in self.poll_transitions()))

    def test_self_held_request_emits_one_wake_without_waiting_ten_minutes(self):
        holder, state = self.acquire("exclusive", task="holding-task")
        self.assertEqual(state, "leased")
        token, state = self.acquire("test", task="nested-task")
        self.assertEqual(state, "queued")
        lines = [line for line in self.poll_transitions() if "host-budget-stuck" in line]
        self.assertEqual(len(lines), 1)
        for expected in (token, "class=test", "waited=0s", "self-held lease", f"pid={os.getpid()}", "task=holding-task"):
            self.assertIn(expected, lines[0])
        self.request("acquire", **self.status()["queue"][0])
        self.stop()
        self.start()
        self.request("acquire", **self.status()["queue"][0])
        self.assertFalse(any("host-budget-stuck" in line for line in self.poll_transitions()))
        self.request("release", token=holder)

    def test_resident_lease_is_not_self_held_under_ordinary_contention(self):
        self.assertEqual(self.acquire("worker", memory=6144, task="resident-task")[1], "leased")
        self.job("sleep 30", kind="exclusive")
        lease = wait_for(lambda: next((l for l in self.status().get("leases", {}).values()
            if l["class"] == "exclusive" and l.get("group")), None))
        token, state = self.acquire("test", task="waiting-task")
        self.assertEqual(state, "queued")
        self.assertFalse(any("host-budget-stuck" in line for line in self.poll_transitions()))
        (self.root / "clock").write_text("722")
        lines = wait_for(lambda: [line for line in self.poll_transitions() if "host-budget-stuck" in line])
        self.assertEqual(len(lines), 1)
        for expected in (token, "queue wait exceeded 10 minutes", f"pid={lease['group']['pid']}", "class=exclusive"):
            self.assertIn(expected, lines[0])

    def test_atomic_races_are_serial_across_homes(self):
        lock = self.root / "exclusive"
        code = f"mkdir {lock} || exit 99; sleep 0.15; rmdir {lock}"
        jobs = [self.job(code, env=dict(os.environ, FM_HOME=str(self.root / f"home-{n}"))) for n in range(6)]
        deadline = time.monotonic() + 60
        for job in jobs:
            out, err = job.communicate(timeout=max(0, deadline - time.monotonic()))
            self.assertEqual(job.returncode, 0, out + err)
        self.assertFalse(self.status()["leases"])

    def test_nested_inheritance_and_atomic_upgrade(self):
        code = f"{CLI} --config {self.root / 'config.json'} run --class build -- /bin/sh -c 'echo nested'"
        job = self.job(code)
        out, err = job.communicate(timeout=15)
        self.assertEqual(job.returncode, 0, err)
        self.assertIn("nested", out)

    def test_stale_missing_invalid_and_old_boot_hold_work(self):
        for field in ({"timestamp": time.time() - 100}, {"uptimeSeconds": 0},
                      {"bootSessionUUID": "old-boot"}, {"schemaVersion": 8},
                      {"_missing": True}, {"_malformed": True}, {"lidClosed": True},
                      {"unavailable": ["power.source"]}, {"lifecycle": "sleeping"}):
            with self.subTest(field=field):
                sample = dict(copy.deepcopy(SAMPLE), **field)
                self.write("input.json", sample)
                time.sleep(0.12)
                result = self.call("run", "--class", "test", "--wait-seconds", "0.01", "--", "/bin/echo", "UNSAFE")
                self.assertEqual(result.returncode, 75, result.stderr)
                self.assertNotIn("UNSAFE", result.stdout)

    def test_queue_cancellation_and_weight_limits(self):
        first = self.job("sleep 1")
        wait_for(lambda: self.status().get("leases"))
        second = self.job("echo UNSAFE", wait=0.2)
        out, err = second.communicate(timeout=5)
        self.assertEqual(second.returncode, 75, err)
        self.assertIn("held: queue deadline reached; retry later", err)
        self.assertNotIn("UNSAFE", out)
        first.communicate(timeout=10)
        self.assertFalse(self.status()["queue"])
        result = self.call("run", "--memory-mib", "9999999", "--", "true")
        self.assertEqual(result.returncode, 75)

    def test_parent_exit_does_not_release_surviving_group(self):
        parent = self.root / "parent-pid"
        started = self.root / "child-started"
        release = self.root / "child-release"
        job = self.job(f'echo $$ > {parent}; (touch {started}; '
            f'while [ ! -e {release} ]; do sleep 0.1; done) & exit 0')
        try:
            wait_for(started.exists)
            wait_for(lambda: int(parent.read_text()) not in resource.process_table())
            wait_for(lambda: self.status().get("leases"))
            self.assertTrue(self.status()["leases"])
            result = self.call("run", "--wait-seconds", "0.2", "--", "true")
            self.assertEqual(result.returncode, 75)
        finally:
            release.touch()
        job.communicate(timeout=10)
        self.assertFalse(self.status()["leases"])

    def test_duplicate_owner_and_stale_socket_recovery(self):
        result = self.call("serve")
        self.assertEqual(result.returncode, 75)
        self.assertIn("already holds", result.stderr)
        self.stop(signal.SIGKILL)
        self.assertTrue(Path(self.config["socketPath"]).exists())
        self.start()
        wait_for(lambda: "recovery hysteresis" in self.status()["reason"])

    def test_crash_preserves_live_reservation_and_partial_writes(self):
        token, rows, directory = self.held_fixture()
        self.stop(signal.SIGKILL)
        (self.root / "state/.resource-interrupted").write_text('{"partial":')
        self.start()
        try:
            wait_for(lambda: self.status().get("ok"), seconds=12)
        except AssertionError:
            self.fail("replacement budget owner did not accept status requests within 12 seconds")
        self.assertIn(token, self.status()["leases"])
        self.assertTrue(directory.exists())
        # Keep the controller alive across owner recovery, then drain its group.
        del rows[900002]
        self.write("process-table.json", rows)
        wait_for(lambda: token not in self.status()["leases"])
        self.assertNotIn(token, self.status()["leases"])
        self.assertFalse(directory.exists())

    def test_reused_pid_is_not_signalled_or_adopted(self):
        victim = subprocess.Popen(["/bin/sleep", "30"], start_new_session=True)
        self.children.append(victim)
        self.stop()
        ledger = json.loads((self.root / "state/ledger.json").read_text())
        wrong = dict(resource.identity(victim.pid), start="reused-pid-old-start")
        token = uuid.uuid4().hex
        ledger["leases"][token] = {"token": token, "class": "test", "memoryMiB": 1024,
            "controller": resource.identity(os.getpid()), "group": wrong, "members": [wrong], "cancelAt": 0}
        self.write("state/ledger.json", ledger)
        self.start()
        lease = wait_for(lambda: self.status().get("leases", {}).get(token))
        self.assertTrue(lease["quarantined"])
        time.sleep(0.3)
        self.assertIsNone(victim.poll())

    def test_emergency_latch_survives_restart_and_explicit_clear(self):
        result = self.call("emergency", "--evidence", "fixture thermal emergency sleep")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.stop()
        self.start()
        wait_for(lambda: self.status().get("emergency"))
        result = self.call("clear-emergency", "--evidence", "short")
        self.assertEqual(result.returncode, 75)
        result = self.call("clear-emergency", "--evidence", "inspected fixture recovery evidence")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(self.status()["emergency"])

    def test_critical_cancels_only_owned_compute(self):
        victim = subprocess.Popen(["/bin/sleep", "30"], start_new_session=True)
        self.children.append(victim)
        job = self.job("trap '' TERM; sleep 30")
        wait_for(lambda: any(l.get("group") for l in self.status().get("leases", {}).values()))
        sample = copy.deepcopy(SAMPLE)
        sample["thermalState"] = "critical"
        self.write("input.json", sample)
        wait_for(lambda: self.status().get("emergency"))
        (self.root / "clock").write_text("124")
        wait_for(lambda: not self.status().get("leases"))
        job.communicate(timeout=10)
        self.assertNotEqual(job.returncode, 0)
        self.assertIsNone(victim.poll())

    def test_stdin_and_environment_caps_are_preserved(self):
        result = self.call("run", "--class", "test", "--", "/bin/sh", "-c", 'read x; printf "%s/%s/%s" "$x" "$GRAPHIFY_MAX_WORKERS" "$FM_RESOURCE_BROWSER_WORKERS"', input="hello\n")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, "hello/1/1")

    def test_manifest_refuses_directory_account_task_and_argv_drift(self):
        directory = self.root / "launch"
        result = self.call("prepare", "--directory", str(directory), "--worktree", str(ROOT),
            "--task", "fixture", "--account-label", "fixture-default", "--", "/bin/echo", "manifest")
        self.assertEqual(result.returncode, 0, result.stderr)
        manifest = directory / "manifest.json"
        result = self.call("run", "--class", "worker", "--manifest", str(manifest), "--", "/bin/echo", "wrong")
        self.assertEqual(result.returncode, 75)
        value = json.loads(manifest.read_text())
        value["accountEnvironment"]["CLAUDE_CONFIG_DIR"] = str(self.root / "missing-account")
        manifest.write_text(json.dumps(value))
        result = self.call("run", "--class", "worker", "--manifest", str(manifest), "--", "/bin/echo", "manifest")
        self.assertEqual(result.returncode, 75)
        self.assertNotIn("manifest\n", result.stdout)

    def test_prepared_hook_adapter_and_stage_wrapper_use_the_owner(self):
        fake = self.root / "fakebin"
        fake.mkdir()
        graph = fake / "graphify"
        graph.write_text('#!/bin/sh\nprintf "graph-workers=%s" "$GRAPHIFY_MAX_WORKERS"\n')
        graph.chmod(0o700)
        env = dict(os.environ, PATH=str(fake) + os.pathsep + os.environ["PATH"])
        directory = self.root / "adapters"
        result = self.call("prepare", "--directory", str(directory), "--worktree", str(ROOT),
            "--task", "fixture", "--account-label", "fixture-default", "--", "true", env=env)
        self.assertEqual(result.returncode, 0, result.stderr)
        result = subprocess.run([str(directory / "bin/graphify"), "update"], text=True, capture_output=True, timeout=12)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, "graph-workers=1")
        env["FM_RESOURCE_CONFIG"] = str(self.root / "config.json")
        result = subprocess.run([str(ROOT / "bin/fm-resource-stage.sh"), "--", "/bin/sh", "-c", 'echo "$FM_RESOURCE_CPU_WORKERS"'], env=env, text=True, capture_output=True, timeout=12)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, "1\n")

    def test_configured_run_honors_gaming_lock_and_queue_deadline(self):
        (self.root / "state/.gaming").touch()
        env = dict(os.environ, FM_HOME=str(self.root))
        env.pop("FM_STATE_OVERRIDE", None)
        with (self.root / "state/.heavy-job.lock").open("w") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            result = self.call("run", "--wait-seconds", "0.2", "--", "echo", "started", env=env)
            self.assertEqual(result.returncode, 75, result.stderr)
            self.assertNotIn("started", result.stdout)
            self.assertFalse(self.status()["leases"])
        result = self.call("run", "--", CLI, "--config", str(self.root / "config.json"),
            "run", "--", "echo", "nested-started", env=env)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("nested-started", result.stdout)

    def test_queued_run_rechecks_gaming_before_starting(self):
        env = dict(os.environ, FM_HOME=str(self.root))
        env.pop("FM_STATE_OVERRIDE", None)
        token, state = self.acquire("test")
        self.assertEqual(state, "leased")
        marker = self.root / "configured-started"
        job = self.job(f'touch {shlex.quote(str(marker))}', env=env)
        wait_for(lambda: self.status().get("queue"))
        (self.root / "state/.gaming").touch()
        holder_started = self.root / "holder-started"
        holder_release = self.root / "holder-release"
        code = f'touch {shlex.quote(str(holder_started))}; while [ ! -e {shlex.quote(str(holder_release))} ]; do sleep 0.1; done'
        holder = subprocess.Popen([CLI, "gaming-run", "--", "/bin/sh", "-c", code], env=env)
        self.children.append(holder)
        wait_for(holder_started.exists)
        self.request("release", token=token)
        wait_for(lambda: select.select([job.stderr], [], [], 0)[0])
        self.assertIn("waiting for gaming heavy-job lock", job.stderr.readline())
        self.assertFalse(marker.exists())
        self.assertFalse(self.status()["leases"])
        holder_release.touch()
        self.assertEqual(holder.wait(timeout=12), 0)
        self.assertEqual(job.wait(timeout=12), 0)
        self.assertTrue(marker.exists())

    def test_monitor_restart_and_source_change_restart_hysteresis(self):
        sample = copy.deepcopy(SAMPLE)
        sample["instanceUUID"] = "restarted-monitor"
        self.write("input.json", sample)
        wait_for(lambda: self.status()["reason"].startswith("recovery hysteresis"))
        result = self.call("run", "--wait-seconds", "0.1", "--", "true")
        self.assertEqual(result.returncode, 75)
        (self.root / "clock").write_text("242")
        wait_for(lambda: self.status()["reason"] == "ready")
        sample["power"].update(source="ac", adapterWatts=65, isCharging=True)
        self.write("input.json", sample)
        wait_for(lambda: self.status()["reason"].startswith("recovery hysteresis"))

    def test_battery_warning_memory_and_numeric_zero(self):
        sample = copy.deepcopy(SAMPLE)
        sample["thermalWarning"] = 0
        sample["performanceWarning"] = 0
        self.write("input.json", sample)
        self.assertEqual(self.call("run", "--class", "test", "--", "true").returncode, 0)
        sample["power"].update(source="battery", adapterWatts=None, batteryPercent=29)
        self.write("input.json", sample)
        wait_for(lambda: "30%" in self.status()["reason"])
        sample["memory"]["pressure"] = "warning"
        self.write("input.json", sample)
        wait_for(lambda: "warning" in self.status()["reason"])
        result = self.call("run", "--wait-seconds", "0.1", "--", "true")
        self.assertEqual(result.returncode, 75)

    def test_recovery_rejects_corrupt_complete_ledger(self):
        self.stop()
        ledger = self.root / "state/ledger.json"
        ledger.write_text('{"incomplete":')
        result = self.call("serve")
        self.assertEqual(result.returncode, 75)
        self.assertEqual(ledger.read_text(), '{"incomplete":')

    def test_capacity_relaxation_preserves_live_leases_queue_and_restart(self):
        old_digest = resource.load_config(str(self.root / "config.json"))[2]
        tokens = []
        for _ in range(12):
            token, state = self.acquire("worker")
            self.assertEqual(state, "leased")
            tokens.append(token)
        queued, state = self.acquire("worker")
        self.assertEqual(state, "queued")
        before = self.status()
        self.stop()
        self.config["maxResidentWorkers"] = 14
        self.write("config.json", self.config)
        self.start()
        after = wait_for(lambda: self.status().get("leases", {}).get(queued) and self.status())
        for token in tokens:
            self.assertEqual(after["leases"][token], before["leases"][token])
        self.assertTrue(all(event in after["events"] for event in before["events"]))
        self.assertEqual(self.acquire("worker")[1], "leased")
        self.assertEqual(self.acquire("worker")[1], "queued")
        path = self.root / "state/transitions.jsonl"
        transitions = [json.loads(line) for line in path.read_text().splitlines()
                       if json.loads(line)["event"] == "host-budget-capacity-relaxed"]
        self.assertEqual(len(transitions), 1)
        for capacity in ({"maxResidentWorkers": 12, "memoryMiB": 10240, "maxHeavyJobs": None},
                         {"maxResidentWorkers": 14, "memoryMiB": 10240, "maxHeavyJobs": None}):
            self.assertIn(json.dumps(capacity, sort_keys=True), transitions[0]["reason"])
        self.stop()
        ledger = json.loads((self.root / "state/ledger.json").read_text())
        _, normalized, digest = resource.load_config(str(self.root / "config.json"))
        self.assertEqual(ledger["configDigest"], digest)
        self.assertEqual(ledger["configPolicy"], normalized)
        self.start()
        after = wait_for(lambda: self.status().get("leases") and self.status())
        self.assertEqual(after["leases"], ledger["leases"])
        self.assertEqual([{key: value for key, value in item.items() if key != "waitedSeconds"}
                          for item in after["queue"]], ledger["queue"])
        self.assertEqual(sum(json.loads(line)["event"] == "host-budget-capacity-relaxed"
                             for line in path.read_text().splitlines()), 1)
        # Controllers launched before the relaxation still maintain their leases.
        self.assertTrue(resource.rpc(self.config, old_digest, op="heartbeat", token=tokens[0])["ok"])
        self.assertTrue(resource.rpc(self.config, old_digest, op="release", token=tokens[0])["ok"])
        with self.assertRaisesRegex(resource.Refusal, "client policy differs"):
            resource.rpc(self.config, "unrelated-policy", op="status")

    def linux_config(self, names):
        self.stop()
        # A fresh fixture ledger avoids changing an existing owner's policy.
        self.config.update(stateDirectory=str(self.root / "linux-state"),
                           telemetrySource="linux", policyMode="on", maxHeavyJobs=2,
                           externalHeavyProcesses=names)
        self.config.pop("monitorPath")
        self.write("config.json", self.config)
        self.write("input.json", {"_missing": True})
        proc = self.root / "proc"
        proc.mkdir()
        (proc / "meminfo").write_text("MemTotal: 33554432 kB\nMemAvailable: 29360128 kB\n")
        (proc / "loadavg").write_text("0.00 0.00 0.00 1/10 100\n")
        self.start()
        wait_for(lambda: self.status().get("policy", {}).get("level") == "Stop")
        # Three independent recovery rungs, without waiting on real dwell time.
        for offset, level in ((152, "Reduced"), (183, "Normal"), (214, "Full")):
            (self.root / "clock").write_text(str(offset))
            wait_for(lambda: self.status().get("policy", {}).get("level") == level)

    def external_process(self, name):
        ready = self.root / (name + ".ready")
        release = self.root / (name + ".release")
        signals = self.root / (name + ".signals")
        code = """import ctypes, signal, sys, time
from pathlib import Path
name, ready, release, signals = sys.argv[1:]
assert ctypes.CDLL(None).prctl(15, name.encode(), 0, 0, 0) == 0
def received(sig, frame):
    with open(signals, 'a') as stream: stream.write(str(sig) + '\\n')
for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP): signal.signal(sig, received)
Path(ready).touch()
while not Path(release).exists(): time.sleep(0.05)
"""
        child = subprocess.Popen([sys.executable, "-c", code, name, str(ready), str(release), str(signals)],
                                 start_new_session=True)
        self.children.append(child)
        wait_for(ready.exists)
        self.assertEqual(Path(f"/proc/{child.pid}/comm").read_text().strip(), name)
        return child, release, signals

    @unittest.skipUnless(sys.platform == "linux", "Linux /proc process observation")
    def test_external_heavy_slot_queues_until_exit_without_signalling(self):
        name = "fmext" + uuid.uuid4().hex[:8]
        external, release, signals = self.external_process(name)
        self.linux_config([name])
        first, state = self.acquire("test")
        self.assertEqual(state, "leased")
        (self.root / "clock").write_text("245")
        second, state = self.acquire("test")
        self.assertEqual(state, "queued")
        snapshot = wait_for(lambda: self.status().get("externalHeavyProcesses") and self.status())
        self.assertIn(str(external.pid), snapshot["externalHeavyProcesses"])
        self.assertEqual(snapshot["availableHeavySlots"], 0)
        self.assertIn(first, snapshot["leases"])
        self.assertTrue(any(item["token"] == second for item in snapshot["queue"]))
        self.assertIsNone(external.poll())
        self.assertFalse(signals.exists())
        release.touch()
        self.assertEqual(external.wait(timeout=5), 0)
        wait_for(lambda: second in self.status().get("leases", {}))
        self.assertEqual(self.status()["externalHeavyProcesses"], {})

    @unittest.skipUnless(sys.platform == "linux", "Linux /proc process observation")
    def test_external_heavy_ignores_partial_names_and_survives_emergency(self):
        name = "fmext" + uuid.uuid4().hex[:8]
        external, release, signals = self.external_process(name)
        self.linux_config([name[:-1]])
        self.assertEqual(self.acquire("test")[1], "leased")
        (self.root / "clock").write_text("245")
        wait_for(lambda: self.status()["policy"]["level"] == "Full")
        second, state = self.acquire("test")
        if state == "queued":
            wait_for(lambda: second in self.status().get("leases", {}))
        self.assertEqual(self.status()["externalHeavyProcesses"], {})
        self.request("emergency", evidence="synthetic emergency for external isolation")
        wait_for(lambda: self.status()["policy"]["level"] == "Stop and cancel")
        self.assertIsNone(external.poll())
        self.assertFalse(signals.exists())
        release.touch()
        self.assertEqual(external.wait(timeout=5), 0)

    @unittest.skipUnless(sys.platform == "linux", "Linux /proc process observation")
    def test_external_heavy_matching_process_is_never_cancelled(self):
        name = "fmext" + uuid.uuid4().hex[:8]
        external, release, signals = self.external_process(name)
        self.linux_config([name])
        managed = self.job("echo started; exec sleep 120")
        wait_for(lambda: select.select([managed.stdout], [], [], 0)[0])
        self.assertEqual(managed.stdout.readline().strip(), "started")
        self.request("emergency", evidence="synthetic emergency for external isolation")
        managed.communicate(timeout=12)
        self.assertNotEqual(managed.returncode, 0)
        snapshot = self.status()
        self.assertEqual(snapshot["policy"]["level"], "Stop and cancel")
        self.assertIn(str(external.pid), snapshot["externalHeavyProcesses"])
        self.assertIsNone(external.poll())
        self.assertNotEqual(Path(f"/proc/{external.pid}/stat").read_text().split(") ", 1)[1][0], "T")
        self.assertFalse(signals.exists())
        release.touch()
        self.assertEqual(external.wait(timeout=5), 0)

    @unittest.skipUnless(sys.platform == "linux", "Linux headroom source")
    def test_linux_headroom_admission_without_monitor_and_invalid_readings_hold(self):
        self.linux_config([])
        wait_for(lambda: not (self.root / "monitor.json").exists())
        self.assertNotIn("power", self.status()["telemetry"])
        self.assertNotIn("thermalState", self.status()["telemetry"])
        job = self.job("printf linux-admitted")
        stdout, stderr = job.communicate(timeout=12)
        self.assertEqual(job.returncode, 0, stderr)
        self.assertEqual(stdout, "linux-admitted")
        wait_for(lambda: not self.status().get("leases"))
        (self.root / "clock").write_text("245")
        (self.root / "proc/loadavg").write_text("9999 0 0 1/10 100\n")
        # An empty heavy slot never waits on load; load still gates concurrent work.
        running, state = self.acquire("test")
        self.assertEqual(state, "leased")
        (self.root / "clock").write_text("276")
        queued, state = self.acquire("test")
        self.assertEqual(state, "queued")
        self.assertEqual(self.status()["availableHeavySlots"], 1)
        self.request("cancel-queued", token=queued)
        self.request("release", token=running)
        (self.root / "proc/loadavg").write_text("0 0 0 1/10 100\n")
        (self.root / "proc/meminfo").write_text("MemTotal: 33554432 kB\nMemAvailable: 1048576 kB\n")
        queued, state = self.acquire("test")
        self.assertEqual(state, "queued")
        self.request("cancel-queued", token=queued)
        (self.root / "proc/meminfo").write_text("MemTotal: 33554432 kB\n")
        queued, state = self.acquire("test")
        self.assertEqual(state, "queued")
        self.assertEqual(self.status()["policy"]["level"], "Stop")
        self.assertIn("unavailable", self.status()["reason"])

    def test_memory_relaxation_admits_existing_queue_and_new_larger_reservation(self):
        token, state = self.acquire("worker", memory=10240)
        self.assertEqual(state, "leased")
        queued, state = self.acquire("worker")
        self.assertEqual(state, "queued")
        self.stop()
        self.config["memoryMiB"] = 12288
        self.write("config.json", self.config)
        self.start()
        leases = wait_for(lambda: self.status().get("leases", {}).get(queued) and self.status()["leases"])
        self.assertEqual(leases[token]["memoryMiB"], 10240)
        self.request("release", token=token)
        self.assertEqual(self.acquire("worker", memory=11264)[1], "leased")

    def test_changed_policy_refuses_tightening_mixed_and_non_capacity_changes(self):
        self.assertEqual(self.acquire("worker")[1], "leased")
        self.stop()
        ledger = self.root / "state/ledger.json"
        before = ledger.read_bytes()
        transitions = (self.root / "state/transitions.jsonl").read_bytes()
        for changes in ({"maxResidentWorkers": 11}, {"memoryMiB": 9216},
                {"memoryMiB": 12288, "maxResidentWorkers": 11},
                {"maxResidentWorkers": 13, "recoverySeconds": 121},
                {"maxResidentWorkers": 13, "graceSeconds": 2},
                {"maxResidentWorkers": 13, "socketPath": str(self.root / "socket/new")},
                {"maxResidentWorkers": 13, "monitorPath": str(self.root / "other-monitor.json")},
                {"maxResidentWorkers": 13, "futureSetting": True}):
            with self.subTest(changes=changes):
                self.write("config.json", dict(self.config, **changes))
                result = self.call("serve")
                self.assertEqual(result.returncode, 75, result.stderr)
                self.assertIn("policy changed; reconcile the existing ledger before changing configuration", result.stderr)
                self.assertEqual(ledger.read_bytes(), before)
                self.assertEqual((self.root / "state/transitions.jsonl").read_bytes(), transitions)

    def test_capacity_relaxation_rejects_relocated_ledger_and_schema_changes(self):
        self.assertEqual(self.acquire("worker")[1], "leased")
        self.stop()
        relocated = self.root / "relocated"
        shutil.copytree(self.root / "state", relocated)
        before = (relocated / "ledger.json").read_bytes()
        self.write("config.json", dict(self.config, stateDirectory=str(relocated), maxResidentWorkers=13))
        result = self.call("serve")
        self.assertEqual(result.returncode, 75, result.stderr)
        self.assertIn("policy changed; reconcile the existing ledger before changing configuration", result.stderr)
        self.assertEqual((relocated / "ledger.json").read_bytes(), before)
        for changes, message in (({"schemaVersion": 2}, "only schemaVersion 1"),
                                 ({"maxHeavyJobs": 0}, "invalid maxHeavyJobs")):
            with self.subTest(changes=changes):
                self.write("config.json", dict(self.config, maxResidentWorkers=13, **changes))
                result = self.call("serve")
                self.assertEqual(result.returncode, 75, result.stderr)
                self.assertIn(message, result.stderr)

    def test_legacy_policy_digest_requires_matching_config_before_relaxation(self):
        token, state = self.acquire("worker")
        self.assertEqual(state, "leased")
        self.stop()
        ledger = json.loads((self.root / "state/ledger.json").read_text())
        ledger.pop("configPolicy")
        self.write("state/ledger.json", ledger)
        before = (self.root / "state/ledger.json").read_bytes()
        self.write("config.json", dict(self.config, maxResidentWorkers=13))
        result = self.call("serve")
        self.assertEqual(result.returncode, 75, result.stderr)
        self.assertIn("policy changed; reconcile the existing ledger before changing configuration", result.stderr)
        self.assertEqual((self.root / "state/ledger.json").read_bytes(), before)
        self.write("config.json", self.config)
        self.start()
        self.assertIn(token, wait_for(lambda: self.status().get("leases")))
        self.stop()
        self.config["maxResidentWorkers"] = 13
        self.write("config.json", self.config)
        self.start()
        self.assertIn(token, wait_for(lambda: self.status().get("leases")))

    def test_relaxation_refuses_policy_that_does_not_match_saved_digest(self):
        self.assertEqual(self.acquire("worker")[1], "leased")
        self.stop()
        ledger = json.loads((self.root / "state/ledger.json").read_text())
        ledger["configPolicy"]["maxResidentWorkers"] = 10
        self.write("state/ledger.json", ledger)
        self.write("config.json", dict(self.config, maxResidentWorkers=11))
        result = self.call("serve")
        self.assertEqual(result.returncode, 75, result.stderr)
        self.assertIn("policy changed; reconcile the existing ledger before changing configuration", result.stderr)

    def test_external_group_cannot_be_bound_to_a_lease(self):
        victim = subprocess.Popen(["/bin/sleep", "30"], start_new_session=True)
        self.children.append(victim)
        digest = resource.load_config(str(self.root / "config.json"))[2]
        token = uuid.uuid4().hex
        result = resource.rpc(self.config, digest, op="acquire", token=token,
            controller=resource.identity(os.getpid()), parent=os.getppid(), **{"class": "test", "memoryMiB": 1024})
        self.assertEqual(result["state"], "leased")
        # A direct child is valid. A forged start identity is never valid, even
        # when its PID still belongs to this user's live process.
        with self.assertRaises(resource.Refusal):
            resource.rpc(self.config, digest, op="bind", token=token,
                group=dict(resource.identity(victim.pid), start="old-start"))
        resource.rpc(self.config, digest, op="release", token=token)
        self.assertIsNone(victim.poll())

    def test_configured_dispatch_executes_its_validated_launch(self):
        script = self.root / "dispatch.sh"
        script.write_text('''#!/usr/bin/env bash
set -eu
. "$1/tests/fixtures.sh"
case_root=$2/dispatch
task_home=$case_root/home
project=$case_root/project
worktree=$case_root/wt
fakebin=$(fm_test_make_spawn_fakebin "$case_root/fake")
fm_test_spawn_home "$task_home" codex
fm_git_worktree "$project" "$worktree" wt-resource
fm_test_spawn_brief "$task_home" budget-fixture
printf '#!/bin/sh\\ntest -d "$CODEX_HOME" || exit 19\\nprintf "resource-probe=%%s\\n" "$FM_TASK_ID"\\nexec "%s/bin/fm-resource-run" status\\n' "$ROOT" > "$fakebin/codex"
chmod +x "$fakebin/codex"
export FM_FAKE_LAUNCH_LOG=$case_root/launch.log
export CLAUDE_CONFIG_DIR=$case_root/unrelated
mkdir -p "$case_root/codex-config"
export CODEX_HOME=$case_root/codex-config
FM_RESOURCE_CONFIG=$2/config.json fm_test_run_spawn "$task_home" "$worktree" "$fakebin" budget-fixture "$project" --mode no-mistakes --yolo off > "$case_root/spawn.out"
cd "$worktree"
export FM_TASK_ID=budget-fixture
unset CODEX_HOME CLAUDE_CONFIG_DIR
PATH="$fakebin:$PATH" /bin/bash -c "$(cat "$case_root/launch.log")"
''')
        result = subprocess.run(["/bin/bash", str(script), str(ROOT), str(self.root)],
            text=True, capture_output=True, timeout=40)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("resource-probe=budget-fixture", result.stdout)
        status = json.loads(result.stdout.split("\n", 1)[1])
        self.assertTrue(any(lease["class"] == "worker" and lease.get("group") for lease in status["leases"].values()))

    def test_supervisor_dispatch_bypasses_full_budget_and_critical_pressure(self):
        self.assertEqual(self.acquire("worker", memory=10240)[1], "leased")
        sample = copy.deepcopy(SAMPLE)
        sample["memory"]["pressure"] = "critical"
        self.write("input.json", sample)
        wait_for(lambda: "critical" in self.status()["reason"])
        script = self.root / "supervisor.sh"
        script.write_text('''#!/usr/bin/env bash
set -eu
. "$1/tests/fixtures.sh"
case_root=$2/supervisor
task_home=$case_root/home
sm=$case_root/secondmate
fakebin=$(fm_test_make_spawn_fakebin "$case_root/fake" make)
fm_test_spawn_home "$task_home" codex
fm_test_spawn_home "$sm" codex
mkdir -p "$sm/bin"
printf '# Firstmate\\n' > "$sm/AGENTS.md"
printf 'budget-supervisor\\n' > "$sm/.fm-secondmate-home"
printf 'Supervise local tasks.\\n' > "$sm/data/charter.md"
printf '%s\\n' 'projects/' 'state/' 'data/' 'config/' '.no-mistakes/' > "$sm/.gitignore"
git -C "$sm" init -q -b main
git -C "$sm" add AGENTS.md .gitignore
git -C "$sm" -c user.name=Tests -c user.email=tests@example.invalid commit -qm initial
fm_test_spawn_brief "$task_home" budget-supervisor
printf '#!/bin/sh\\ntest -n "$FM_RESOURCE_CONFIG" || exit 19\\ncase "$(command -v make)" in */resource-*/bin/make) ;; *) exit 20 ;; esac\\nprintf "supervisor-probe\\\\n"\\nexec "%s/bin/fm-resource-run" status\\n' "$ROOT" > "$fakebin/codex"
chmod +x "$fakebin/codex"
export FM_FAKE_LAUNCH_LOG=$case_root/launch.log
FM_RESOURCE_CONFIG=$2/config.json fm_test_run_spawn "$task_home" "$sm" "$fakebin" budget-supervisor "$sm" --secondmate > "$case_root/spawn.out"
cd "$sm"
PATH="$fakebin:$PATH" /bin/bash -c "$(cat "$case_root/launch.log")"
''')
        result = subprocess.run(["/bin/bash", str(script), str(ROOT), str(self.root)],
            text=True, capture_output=True, timeout=40)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("supervisor-probe", result.stdout)
        status = json.loads(result.stdout.split("\n", 1)[1])
        self.assertEqual(len(status["leases"]), 1)
        self.assertFalse(status["queue"])

    def test_browser_stage_isolates_profile_session_and_server(self):
        env = dict(os.environ, CHROME_DEVTOOLS_AXI_AUTO_CONNECT="1",
            CHROME_DEVTOOLS_AXI_BROWSER_URL="http://unrelated.invalid", CHROME_DEVTOOLS_AXI_SESSION="default")
        code = 'cat "$FM_RESOURCE_BROWSER_MANIFEST"; test -d "$FM_RESOURCE_BROWSER_PROFILE"; test "$CHROME_DEVTOOLS_AXI_AUTO_CONNECT" = 0; test -z "${CHROME_DEVTOOLS_AXI_BROWSER_URL:-}"'
        result = self.call("run", "--class", "browser", "--", "/bin/sh", "-c", code, env=env)
        self.assertEqual(result.returncode, 0, result.stderr)
        manifest = json.loads(result.stdout)
        self.assertTrue(manifest["session"].startswith("fm-resource-"))
        self.assertFalse(manifest["reuseServer"])
        self.assertGreater(manifest["serverPort"], 0)
        self.assertFalse(Path(manifest["profile"]).parent.exists())
        result = self.call("run", "--class", "browser", "--", "chrome-devtools-axi", "start")
        self.assertEqual(result.returncode, 75)

    def test_browser_client_requires_and_inherits_composite_lifetime(self):
        fake = self.root / "browser-bin"
        fake.mkdir()
        client = fake / "chrome-devtools-axi"
        client.write_text("#!" + sys.executable + "\n" + '''import json, os, subprocess
from pathlib import Path
manifest = json.loads(Path(os.environ["FM_RESOURCE_BROWSER_MANIFEST"]).read_text())
status = json.loads(subprocess.check_output([os.environ["CLIENT_RESOURCE_CLI"],
    "--config", os.environ["FM_RESOURCE_CONFIG"], "status"], text=True))
print(json.dumps({"lease": os.environ["FM_RESOURCE_LEASE"],
    "profile": os.environ["FM_RESOURCE_BROWSER_PROFILE"], "manifest": manifest,
    "leases": list(status["leases"])}))
''')
        client.chmod(0o700)
        env = dict(os.environ, PATH=str(fake) + os.pathsep + os.environ["PATH"], CLIENT_RESOURCE_CLI=CLI)
        directory = self.root / "browser-adapters"
        result = self.call("prepare", "--directory", str(directory), "--worktree", str(ROOT),
            "--task", "browser-client", "--account-label", "fixture-default", "--", "true", env=env)
        self.assertEqual(result.returncode, 0, result.stderr)
        adapter = str(directory / "bin/chrome-devtools-axi")
        direct = [CLI, "--config", str(self.root / "config.json"), "run", "--class", "browser", "--", str(client)]
        driver = self.root / "browser-client-driver.py"
        driver.write_text('''import json, subprocess, sys
for command in json.loads(sys.argv[1]):
    result = subprocess.run(command, text=True, capture_output=True, timeout=10)
    if result.returncode:
        sys.stderr.write(result.stderr)
        sys.exit(result.returncode)
    print(result.stdout, end="")
''')
        result = self.call("run", "--class", "browser", "--", sys.executable, str(driver),
            json.dumps([[adapter, "rpc"], [*direct, "rpc"]]), env=env)
        self.assertEqual(result.returncode, 0, result.stderr)
        records = [json.loads(line) for line in result.stdout.splitlines()]
        self.assertEqual(len(records), 2)
        self.assertEqual(records[0], records[1])
        for record in records:
            self.assertEqual(record["leases"], [record["lease"]])
            self.assertEqual(record["manifest"]["lease"], record["lease"])
            self.assertEqual(record["manifest"]["profile"], record["profile"])
        for command in ([adapter, "rpc"], [*direct, "rpc"]):
            for inherited in (False, True):
                with self.subTest(command=command, forged=inherited):
                    outside = env.copy()
                    outside.pop("FM_RESOURCE_LEASE", None)
                    outside.pop("FM_RESOURCE_BROWSER_PROFILE", None)
                    if inherited:
                        outside.update(FM_RESOURCE_LEASE=uuid.uuid4().hex,
                            FM_RESOURCE_BROWSER_PROFILE=records[0]["profile"])
                    result = subprocess.run(command, text=True, capture_output=True, timeout=10, env=outside)
                    self.assertEqual(result.returncode, 75, result.stderr)
                    self.assertEqual(result.stdout, "")
            result = self.call("run", "--class", "exclusive", "--", *command, env=env)
            self.assertEqual(result.returncode, 75, result.stderr)
            self.assertEqual(result.stdout, "")

    def test_browser_bridge_inherits_after_environment_filtering_and_timeout_leaves_no_queue(self):
        fake = self.root / "mcp-bin"
        fake.mkdir()
        npx = fake / "npx"
        npx.write_text("#!" + sys.executable + '''
import json, os, subprocess, sys, time
state = json.loads(subprocess.check_output([os.environ["CLIENT_RESOURCE_CLI"],
    "--config", os.environ["FM_RESOURCE_CONFIG"], "status"], text=True))
print(json.dumps({"token": os.environ["FM_RESOURCE_LEASE"], "queue": state["queue"],
    "leases": list(state["leases"]), "groups": list(state["leases"].values())[0].get("browserGroups", [])}), flush=True)
if "--fixture-timeout" in sys.argv:
    time.sleep(30)
''')
        npx.chmod(0o700)
        env = dict(os.environ, PATH=str(fake) + os.pathsep + os.environ["PATH"])
        directory = self.root / "mcp-adapters"
        result = self.call("prepare", "--directory", str(directory), "--worktree", str(ROOT),
            "--task", "browser-bridge", "--account-label", "default", "--", "true", env=env)
        self.assertEqual(result.returncode, 0, result.stderr)
        adapter = str(directory / "bin/npx")
        driver = self.root / "bridge-driver.py"
        # The real MCP transport filters out FM_RESOURCE_* but preserves PATH;
        # the bridge itself is detached from the caller's process group.
        driver.write_text('''import json, os, signal, subprocess, sys
bridge = "import os,subprocess,sys; env={k:v for k,v in os.environ.items() if k in ('HOME','PATH')}; env['CLIENT_RESOURCE_CLI']=sys.argv[1]; sys.exit(subprocess.call(['npx','-y','chrome-devtools-mcp@latest',*sys.argv[2:]],env=env))"
for timeout in (False, True):
    child = subprocess.Popen([sys.executable, "-c", bridge, sys.argv[1], *(["--fixture-timeout"] if timeout else [])],
        start_new_session=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    try:
        if timeout:
            line = child.stdout.readline()
            try:
                child.wait(timeout=0.1)
                raise AssertionError("fixture bridge should still be running")
            except subprocess.TimeoutExpired:
                os.killpg(child.pid, signal.SIGTERM)
            child.communicate(timeout=5)
            print(line, end="")
        else:
            out, err = child.communicate(timeout=8)
            assert child.returncode == 0, err
            print(out, end="")
    finally:
        if child.poll() is None:
            os.killpg(child.pid, signal.SIGKILL)
            child.communicate(timeout=5)
''')
        result = self.call("run", "--class", "browser", "--", sys.executable, str(driver), CLI,
            env=dict(env, PATH=str(directory / "bin") + os.pathsep + env["PATH"]))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        records = [json.loads(line) for line in result.stdout.splitlines()]
        self.assertEqual(len(records), 2)
        for record in records:
            self.assertEqual(record["leases"], [record["token"]])
            self.assertFalse(record["queue"])
            self.assertTrue(record["groups"])
        self.assertEqual(records[0]["token"], records[1]["token"])
        wait_for(lambda: not self.status()["leases"])
        self.assertFalse(self.status()["queue"])
        # Without an ancestor browser reservation the bridge queues for its own.
        env["CLIENT_RESOURCE_CLI"] = CLI
        holder, _ = self.acquire("exclusive")
        bridge = subprocess.Popen([adapter, "-y", "chrome-devtools-mcp@latest"],
            env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        self.children.append(bridge)
        wait_for(lambda: [q for q in self.status()["queue"] if q["class"] == "browser"])
        bridge.terminate()
        self.assertEqual(bridge.wait(timeout=5), 130)
        self.assertFalse(self.status()["queue"])
        self.request("release", token=holder)
        result = subprocess.run([adapter, "-y", "chrome-devtools-mcp@latest"],
            env=env, text=True, capture_output=True, timeout=15)
        self.assertEqual(result.returncode, 0, result.stderr)
        record = json.loads(result.stdout)
        self.assertEqual(record["leases"], [record["token"]])
        self.assertFalse(record["groups"])
        wait_for(lambda: not self.status()["leases"])
        self.assertFalse(self.status()["queue"])
        # An owner that predates bridge recovery still admits a browser lease.
        (self.root / "legacy-owner").write_text("")
        result = subprocess.run([adapter, "-y", "chrome-devtools-mcp@latest"],
            env=env, text=True, capture_output=True, timeout=15)
        self.assertEqual(result.returncode, 0, result.stderr)
        record = json.loads(result.stdout)
        self.assertEqual(record["leases"], [record["token"]])
        wait_for(lambda: not self.status()["leases"])
        self.assertFalse(self.status()["queue"])

    def test_axi_bridge_inherits_the_stage_browser_lease_without_queueing(self):
        fake = self.root / "axi-bin"
        fake.mkdir()
        npx = fake / "npx"
        npx.write_text("#!" + sys.executable + '''
import json, os, subprocess
state = json.loads(subprocess.check_output([os.environ["CLIENT_RESOURCE_CLI"],
    "--config", os.environ["FM_RESOURCE_CONFIG"], "status"], text=True))
print(json.dumps({"token": os.environ["FM_RESOURCE_LEASE"], "queue": state["queue"],
    "leases": list(state["leases"]), "groups": list(state["leases"].values())[0].get("browserGroups", [])}), flush=True)
''')
        # Like chrome-devtools-axi, start a detached bridge with the caller's
        # environment; its MCP stdio transport may filter lease variables.
        axi = fake / "chrome-devtools-axi"
        axi.write_text("#!" + sys.executable + '''
import subprocess, sys
bridge = "import os,subprocess,sys; env=dict(os.environ) if sys.argv[1]=='full' else {k:v for k,v in os.environ.items() if k in ('HOME','PATH','CLIENT_RESOURCE_CLI')}; sys.exit(subprocess.call(['npx','-y','chrome-devtools-mcp@latest'],env=env))"
child = subprocess.Popen([sys.executable, "-c", bridge, sys.argv[-1]], start_new_session=True, stdout=subprocess.PIPE, text=True)
print(child.communicate(timeout=10)[0], end="")
sys.exit(child.returncode)
''')
        npx.chmod(0o700)
        axi.chmod(0o700)
        env = dict(os.environ, PATH=str(fake) + os.pathsep + os.environ["PATH"], CLIENT_RESOURCE_CLI=CLI)
        directory = self.root / "axi-adapters"
        result = self.call("prepare", "--directory", str(directory), "--worktree", str(ROOT),
            "--task", "axi-bridge", "--account-label", "default", "--", "true", env=env)
        self.assertEqual(result.returncode, 0, result.stderr)
        driver = self.root / "axi-driver.py"
        driver.write_text('''import subprocess
for variant in ("filtered", "full"):
    result = subprocess.run(["chrome-devtools-axi", variant], capture_output=True, text=True, timeout=10)
    assert result.returncode == 0, result.stderr
    print(result.stdout, end="")
''')
        result = self.call("run", "--class", "browser", "--", sys.executable, str(driver),
            env=dict(env, PATH=str(directory / "bin") + os.pathsep + env["PATH"]))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        records = [json.loads(line) for line in result.stdout.splitlines()]
        self.assertEqual(len(records), 2)
        for record in records:
            self.assertEqual(record["leases"], [record["token"]])
            self.assertFalse(record["queue"])
            self.assertTrue(record["groups"])
        self.assertEqual(records[0]["token"], records[1]["token"])
        wait_for(lambda: not self.status()["leases"])
        self.assertFalse(self.status()["queue"])

    def test_thermal_hold_recovers_after_doubled_fair_dwell(self):
        sample = copy.deepcopy(SAMPLE)
        sample["thermalState"] = "serious"
        self.write("input.json", sample)
        wait_for(lambda: "serious" in self.status()["reason"])
        sample["thermalState"] = "fair"
        self.write("input.json", sample)
        wait_for(lambda: self.status()["reason"].startswith("recovery hysteresis: 240s"))
        (self.root / "clock").write_text("242")
        self.assertEqual(self.call("run", "--wait-seconds", "0.1", "--", "true").returncode, 75)
        # Re-heating restarts the doubled dwell rather than counting earlier time.
        sample["thermalState"] = "serious"
        self.write("input.json", sample)
        wait_for(lambda: "serious" in self.status()["reason"])
        sample["thermalState"] = "fair"
        self.write("input.json", sample)
        wait_for(lambda: self.status()["reason"].startswith("recovery hysteresis: 240s"))
        (self.root / "clock").write_text("363")
        self.assertTrue(self.status()["reason"].startswith("recovery hysteresis"))
        (self.root / "clock").write_text("483")
        wait_for(lambda: self.status()["reason"] == "ready")
        self.assertEqual(self.call("run", "--wait-seconds", "3", "--", "true").returncode, 0)
        # The doubled dwell applies once; a later non-thermal hold uses the base window.
        sample["memory"]["pressure"] = "warning"
        self.write("input.json", sample)
        wait_for(lambda: self.status()["reason"] == resource.MEMORY_WARNING)
        sample["memory"]["pressure"] = "normal"
        self.write("input.json", sample)
        wait_for(lambda: self.status()["reason"].startswith("recovery hysteresis: 120s"))

    def test_os_thermal_warning_also_takes_the_doubled_dwell(self):
        sample = copy.deepcopy(SAMPLE)
        sample["thermalWarning"] = True
        self.write("input.json", sample)
        wait_for(lambda: "thermal warning" in self.status()["reason"])
        sample["thermalWarning"] = False
        self.write("input.json", sample)
        wait_for(lambda: self.status()["reason"].startswith("recovery hysteresis: 240s"))

    def test_fresh_post_sleep_sample_restarts_recovery(self):
        (self.root / "sleep-offset").write_text("60")
        wait_for(lambda: "recovery hysteresis" in self.status()["reason"])
        self.assertEqual(self.call("run", "--wait-seconds", "0.1", "--", "true").returncode, 75)
        (self.root / "clock").write_text("242")
        wait_for(lambda: self.status()["reason"] == "ready")

    def test_wake_power_log_latches_cancels_and_survives_restart(self):
        job = self.job("sleep 30")
        wait_for(lambda: any(l.get("group") for l in self.status().get("leases", {}).values()))
        # pmset has second precision; ensure the event is after the last sample.
        self.server.send_signal(signal.SIGSTOP)
        try:
            time.sleep(1.1)
            event_time = float((self.root / "wall-epoch").read_text()) + time.monotonic()
            stamp = datetime.datetime.fromtimestamp(event_time, datetime.timezone.utc).strftime("%Y-%m-%d %H:%M:%S %z")
            self.write("pmset.json", {"output": stamp + " Sleep Entering Sleep state due to 'Thermal Emergency Sleep' Using Batt (Charge:68%)"})
            sample = copy.deepcopy(SAMPLE)
            sample["thermalState"] = "serious"
            self.write("input.json", sample)
            (self.root / "sleep-offset").write_text("60")
        finally:
            self.server.send_signal(signal.SIGCONT)
        state = wait_for(lambda: self.status().get("emergency"))
        self.assertIn(stamp, state["cause"])
        self.assertNotEqual(job.wait(timeout=8), 0)
        self.write("input.json", SAMPLE)
        self.stop()
        self.start()
        self.assertEqual(self.status()["emergency"], state)
        (self.root / "clock").write_text("1000")
        self.assertEqual(self.call("run", "--wait-seconds", "0.1", "--", "true").returncode, 75)
        self.assertIn(self.status()["powerLogCheck"]["state"], ("emergency", "clear"))
        self.assertEqual(self.call("clear-emergency", "--evidence", "inspected simulated sleep evidence").returncode, 0)
        self.assertIsNone(self.status()["emergency"])

    def test_wake_log_absent_old_unrelated_and_failure_do_not_latch(self):
        old = "2020-11-10 22:52:15 -0500 Sleep Entering Sleep state due to 'Thermal Emergency Sleep'"
        for offset, fixture in enumerate(({}, {"output": old},
                {"output": "2026-11-10 22:51:55 -0500 Sleep Entering Sleep state due to 'Clamshell Sleep'"},
                {"returncode": 1}), 1):
            with self.subTest(fixture=fixture):
                previous = self.status().get("powerLogCheck")
                self.write("pmset.json", fixture)
                (self.root / "sleep-offset").write_text(str(offset * 60))
                expected = "unavailable" if fixture.get("returncode") else "clear"
                wait_for(lambda: self.status().get("powerLogCheck") != previous and
                    (self.status().get("powerLogCheck") or {}).get("state") == expected)
                self.assertIsNone(self.status()["emergency"])
                self.assertIsNone(json.loads((self.root / "state/ledger.json").read_text())["emergency"])

    def test_ac_low_battery_blocks_and_cancels(self):
        job = self.job("sleep 30")
        wait_for(lambda: any(l.get("group") for l in self.status().get("leases", {}).values()))
        sample = copy.deepcopy(SAMPLE)
        sample["power"].update(source="ac", adapterWatts=65, isCharging=True, batteryPercent=29)
        self.write("input.json", sample)
        wait_for(lambda: "30%" in self.status()["reason"])
        self.assertEqual(self.call("run", "--wait-seconds", "0.1", "--", "true").returncode, 75)
        self.assertIsNone(job.poll())
        sample["power"]["batteryPercent"] = 10
        self.write("input.json", sample)
        wait_for(lambda: not self.status().get("leases"))
        job.communicate(timeout=10)
        self.assertNotEqual(job.returncode, 0)

    def test_nested_browser_setup_uses_one_outer_lease(self):
        script = self.root / "browser.sh"
        script.write_text('cat "$FM_RESOURCE_BROWSER_MANIFEST"; test -d "$FM_RESOURCE_BROWSER_PROFILE"; test -n "$FM_RESOURCE_SERVER_PORT"')
        result = self.call("run", "--class", "exclusive", "--", CLI,
            "--config", str(self.root / "config.json"), "run", "--class", "browser", "--", "/bin/sh", str(script))
        self.assertEqual(result.returncode, 0, result.stderr)
        manifest = json.loads(result.stdout)
        self.assertFalse(Path(manifest["profile"]).parent.exists())
        self.assertFalse(self.status()["leases"])

    def test_browser_cleanup_waits_for_descendants_and_survives_restart(self):
        job = self.job('cat "$FM_RESOURCE_BROWSER_MANIFEST"; sleep 30 & sleep 3; exit 0', kind="browser")
        manifest = json.loads(job.stdout.readline())
        self.assertTrue(Path(manifest["profile"]).is_dir())
        wait_for(lambda: any(len(l.get("members", [])) > 1 for l in self.status().get("leases", {}).values()))
        self.stop(signal.SIGKILL)
        self.start()
        wait_for(lambda: self.status().get("leases"))
        self.assertTrue(Path(manifest["profile"]).is_dir())
        sample = copy.deepcopy(SAMPLE)
        sample["power"]["batteryPercent"] = 10
        self.write("input.json", sample)
        wait_for(lambda: not self.status().get("leases"))
        self.assertFalse(Path(manifest["profile"]).parent.exists())
        job.communicate(timeout=10)

    def test_runner_options_and_package_script_environment(self):
        fake = self.root / "runners"
        fake.mkdir()
        for name, argv, expected in (("playwright", ["install", "chromium"], []),
                ("playwright", ["show-report"], []), ("playwright", ["test"], ["--workers=1"]),
                ("nix-build", ["."], ["--max-jobs", "1", "--cores", "2"]),
                ("npm", ["run", "test"], [])):
            with self.subTest(name=name, argv=argv):
                tool = fake / name
                tool.write_text("#!" + sys.executable + "\nimport json, os, sys\nprint(json.dumps([sys.argv[1:], {k:v for k,v in os.environ.items() if k.startswith('VITEST_')}]))\n")
                tool.chmod(0o700)
                result = self.call("run", "--class", "exclusive", "--", str(tool), *argv)
                self.assertEqual(result.returncode, 0, result.stderr)
                actual, env = json.loads(result.stdout)
                self.assertEqual(actual, argv + expected)
                for key in ("VITEST_MAX_WORKERS", "VITEST_MAX_THREADS", "VITEST_MAX_FORKS"):
                    self.assertEqual(env[key], "1")

    def test_package_scripts_cap_node_and_playwright_workers(self):
        fake = self.root / "package-runners"
        fake.mkdir()
        for name in ("node", "playwright", "probe"):
            tool = fake / name
            tool.write_text("#!" + sys.executable + "\nimport json, sys\nprint(json.dumps(sys.argv[1:]))\n")
            tool.chmod(0o700)
        for name in ("npm", "pnpm", "yarn"):
            tool = fake / name
            tool.write_text("#!" + sys.executable + '''
import json, shlex, subprocess, sys
args = sys.argv[1:]
script = args.pop(0)
if script in ("run", "run-script"):
    script = args.pop(0)
if args[:1] == ["--"]:
    args.pop(0)
command = json.load(open("package.json"))["scripts"][script]
sys.exit(subprocess.call(command + " " + shlex.join(args), shell=True))
''')
            tool.chmod(0o700)
        env = dict(os.environ, PATH=str(fake) + os.pathsep + os.environ["PATH"],
            FM_RESOURCE_TEST_HEARTBEAT_INTERVAL="0.05")
        adapters = self.root / "script-adapters"
        result = self.call("prepare", "--directory", str(adapters), "--worktree", str(ROOT),
            "--task", "scripts", "--account-label", "default", "--", "true", env=env)
        self.assertEqual(result.returncode, 0, result.stderr)
        # Model project-local executable precedence for these fake package managers.
        # Node resolves through its adapter here; Playwright is local.
        local = self.root / "node_modules" / ".bin"
        local.mkdir(parents=True)
        (fake / "playwright").rename(local / "playwright")
        env["PATH"] = os.pathsep.join((str(local), str(adapters / "bin"), env["PATH"]))
        for power, workers in (({"source": "ac", "adapterWatts": 140, "isCharging": True}, 2), ({}, 1)):
            sample = copy.deepcopy(SAMPLE)
            sample["power"].update(power)
            self.write("input.json", sample)
            wait_for(lambda: self.status().get("telemetry", {}).get("power") == sample["power"])
            clock = self.root / "clock"
            clock.write_text(str(int(clock.read_text()) + 121))
            wait_for(lambda: self.status()["reason"] == "ready")
            for runner, script, expected in (
                    ("node", "node --test --test-concurrency=99 sample.test.js",
                        ["--test", f"--test-concurrency={workers}", "sample.test.js"]),
                    ("node-options", "node --env-file .env --test --test-name-pattern --test-concurrency=99 sample.test.js",
                        ["--env-file", ".env", "--test", f"--test-concurrency={workers}", "--test-name-pattern", "--test-concurrency=99", "sample.test.js"]),
                    ("playwright", "playwright test --workers=99 sample.spec.js",
                        ["test", "--workers=99", "sample.spec.js", "--workers=1"]),
                    ("other", "probe sample.js", ["sample.js"])):
                self.write("package.json", {"scripts": {"test": script, "check": script}})
                for name in ("npm", "pnpm", "yarn"):
                    for argv in (["run", "check"], ["test"]):
                        with self.subTest(power=power, runner=runner, name=name, argv=argv):
                            # Exercise both direct leasing and the PATH adapter's
                            # inherited-lease path through the executable API.
                            command = [str(fake / name), *argv]
                            if argv[0] == "test":
                                command = [CLI, "--config", str(self.root / "config.json"),
                                    "tool", "--name", name, "--executable", str(fake / name), "--", *argv]
                            result = self.call("run", "--class", "exclusive", "--", *command,
                                cwd=self.root, env=env)
                            self.assertEqual(result.returncode, 0, result.stderr)
                            actual = json.loads(result.stdout)
                            self.assertEqual(actual, expected)

    def test_package_runner_compounds_do_not_silently_escape_limits(self):
        fake = self.root / "npm"
        fake.write_text('#!/bin/sh\necho UNCAPPED\n')
        fake.chmod(0o700)
        for script in ("playwright test && echo finished", "playwright test; echo finished", "playwright test -- sample.js",
                "echo preparing && playwright test", "echo preparing && node --test",
                "node --test && echo finished", "probe node --test playwright test"):
            with self.subTest(script=script):
                self.write("package.json", {"scripts": {"test": script}})
                result = self.call("run", "--class", "exclusive", "--", str(fake), "test", cwd=self.root)
                self.assertEqual(result.returncode, 75, result.stderr)
                self.assertNotIn("UNCAPPED", result.stdout)
                self.assertIn("simple runner command", result.stderr)
                self.assertFalse(self.status()["leases"])

    def test_package_forwarded_runner_terminators_are_refused(self):
        self.write("package.json", {"scripts": {"test": "playwright test"}})
        for name in ("npm", "pnpm", "yarn"):
            tool = self.root / name
            tool.write_text("#!" + sys.executable + "\nimport json, sys\nprint(json.dumps(sys.argv[1:]))\n")
            tool.chmod(0o700)
            terminators = ["--", "--"] if name == "npm" else ["--"]
            for invocation in (["run", "test"], ["test"]):
                with self.subTest(name=name, invocation=invocation):
                    result = self.call("run", "--class", "exclusive", "--", str(tool), *invocation,
                        *terminators, "--custom=value", cwd=self.root)
                    self.assertEqual(result.returncode, 75, result.stderr)
                    self.assertFalse(result.stdout)
                    self.assertIn("simple runner command", result.stderr)
                    self.assertFalse(self.status()["leases"])
            if name == "npm":
                result = self.call("run", "--class", "exclusive", "--", str(tool), "run", "test", "--", "--custom=value", cwd=self.root)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(json.loads(result.stdout), ["run", "test", "--", "--custom=value", "--workers=1"])

    @unittest.skipUnless(shutil.which("npm") and shutil.which("node"), "npm and node required")
    def test_real_npm_package_selection_caps_only_selected_runner(self):
        env = dict(os.environ, FM_RESOURCE_TEST_HEARTBEAT_INTERVAL="0.05")
        ui = self.root / "ui"
        ui.mkdir()
        for directory in (self.root, ui):
            local = directory / "node_modules" / ".bin"
            local.mkdir(parents=True)
            tool = local / "playwright"
            tool.write_text("#!" + sys.executable + "\nimport json, sys\nprint(json.dumps(sys.argv[1:]))\n")
            tool.chmod(0o700)
            (directory / "probe.cjs").write_text("console.log(JSON.stringify(process.argv.slice(2)))")
        (self.root / "user.npmrc").write_text("")
        for root_runner, selected_runner in (("node probe.cjs", "playwright test"), ("playwright test", "node probe.cjs")):
            self.write("package.json", {"private": True, "workspaces": ["ui"], "scripts": {"test": root_runner}})
            self.write("ui/package.json", {"name": "playwright", "version": "1.0.0", "scripts": {"test": selected_runner}})
            for argv in (["--prefix", "ui", "run", "test"], ["run", "test", "--prefix=ui"],
                    ["run", "test", "--workspace", "ui"], ["--workspace=playwright", "run", "test"],
                    ["run", "--workspace", "playwright", "test"], ["run", "test", "-w", "ui"],
                    ["--loglevel", "error", "--prefix", "ui", "run", "test"],
                    ["--userconfig", str(self.root / "user.npmrc"), "--prefix", "ui", "run", "test"],
                    ["--loglevel=error", "--userconfig=" + str(self.root / "user.npmrc"), "-C", "ui", "run", "test"],
                    ["run", "--loglevel", "error", "test", "--workspace", "ui"],
                    ["-C", "ui", "run", "test"]):
                with self.subTest(root_runner=root_runner, argv=argv):
                    result = self.call("run", "--class", "exclusive", "--", shutil.which("npm"), *argv, cwd=self.root, env=env)
                    self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                    self.assertEqual(json.loads(result.stdout.splitlines()[-1]),
                        ["test", "--workers=1"] if selected_runner == "playwright test" else [])

    def test_package_directory_and_workspace_selection_through_adapters(self):
        ui = self.root / "ui"
        ui.mkdir()
        fake = self.root / "selection-bin"
        fake.mkdir()
        for name in ("pnpm", "yarn"):
            tool = fake / name
            tool.write_text("#!" + sys.executable + '''
import json, os, shlex, subprocess, sys
args = sys.argv[1:]
while args[0] in ("--dir", "-C", "--cwd", "--filter", "-F", "workspace") or "=" in args[0]:
    option, equals, target = args.pop(0).partition("=")
    if not equals:
        target = args.pop(0)
    os.chdir("ui" if option in ("--filter", "-F", "workspace") else target)
script = args.pop(0)
if script == "run":
    script = args.pop(0)
command = json.load(open("package.json"))["scripts"][script]
sys.exit(subprocess.call(command + " " + shlex.join(args), shell=True))
''')
            tool.chmod(0o700)
        local = ui / "node_modules" / ".bin"
        local.mkdir(parents=True)
        for name in ("playwright", "probe"):
            tool = local / name
            tool.write_text("#!" + sys.executable + "\nimport json, sys\nprint(json.dumps(sys.argv[1:]))\n")
            tool.chmod(0o700)
        env = dict(os.environ, PATH=os.pathsep.join((str(local), str(fake), os.environ["PATH"])),
            FM_RESOURCE_TEST_HEARTBEAT_INTERVAL="0.05")
        adapters = self.root / "selection-adapters"
        result = self.call("prepare", "--directory", str(adapters), "--worktree", str(ROOT),
            "--task", "selection", "--account-label", "default", "--", "true", env=env)
        self.assertEqual(result.returncode, 0, result.stderr)
        for selected_runner in ("playwright test", "probe"):
            self.write("package.json", {"workspaces": ["ui"], "scripts": {"test": "playwright test"}})
            self.write("ui/package.json", {"name": "budget-ui", "scripts": {"test": selected_runner}})
            for name, argv in (("pnpm", ["--dir", "ui", "run", "test"]),
                    ("pnpm", ["-C", "ui", "test"]), ("pnpm", ["--filter=budget-ui", "run", "test"]),
                    ("yarn", ["--cwd", "ui", "run", "test"]), ("yarn", ["workspace", "budget-ui", "run", "test"])):
                with self.subTest(runner=selected_runner, name=name, argv=argv):
                    result = self.call("run", "--class", "exclusive", "--", "/bin/sh", "-c", 'exec "$@"',
                        "adapter", str(adapters / "bin" / name), *argv, cwd=self.root, env=env)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertEqual(json.loads(result.stdout), ["test", "--workers=1"] if selected_runner == "playwright test" else [])
        result = self.call("run", "--class", "exclusive", "--", str(adapters / "bin/pnpm"),
            "--filter", "missing", "run", "test", cwd=self.root, env=env)
        self.assertEqual(result.returncode, 75, result.stderr)
        self.assertFalse(result.stdout)

    def test_node_adapter_preserves_lower_limits_and_executes_real_node(self):
        fake = self.root / "node-bin"
        fake.mkdir()
        node = fake / "node"
        node.write_text("#!" + sys.executable + "\nimport json, os, sys\nprint(json.dumps([sys.argv[1:], os.getpid()]))\n")
        node.chmod(0o700)
        env = dict(os.environ, PATH=str(fake) + os.pathsep + os.environ["PATH"])
        adapters = self.root / "node-adapters"
        result = self.call("prepare", "--directory", str(adapters), "--worktree", str(ROOT),
            "--task", "node-limits", "--account-label", "default", "--", "true", env=env)
        self.assertEqual(result.returncode, 0, result.stderr)
        adapter = str(adapters / "bin/node")
        driver = self.root / "node-driver.py"
        driver.write_text('''import json, subprocess, sys
for argv in json.loads(sys.argv[2]):
    child = subprocess.Popen([sys.argv[1], *argv], text=True, stdout=subprocess.PIPE)
    output = json.loads(child.communicate(timeout=10)[0])
    assert child.returncode == 0
    assert output[1] == child.pid, "adapter must exec real node"
    print(json.dumps(output[0]))
''')
        for power, cap in (({"source": "ac", "adapterWatts": 140, "isCharging": True}, 2), ({}, 1)):
            sample = copy.deepcopy(SAMPLE)
            sample["power"].update(power)
            self.write("input.json", sample)
            wait_for(lambda: self.status().get("telemetry", {}).get("power") == sample["power"])
            clock = self.root / "clock"
            clock.write_text(str(int(clock.read_text()) + 121))
            wait_for(lambda: self.status()["reason"] == "ready")
            cases = [
                (["--test", "--experimental-test-coverage", "--test-coverage-exclude", "fixtures/**", "--test-concurrency=99", "file.js"],
                    ["--test", "--experimental-test-coverage", "--test-coverage-exclude", "fixtures/**", f"--test-concurrency={cap}", "file.js"]),
                (["--test", "--test_concurrency=99", "file.js"], ["--test", f"--test-concurrency={cap}", "file.js"]),
                (["--env_file", ".env", "--test", "--test_concurrency", "1", "file.js"],
                    ["--env_file", ".env", "--test", "--test_concurrency", "1", "file.js"]),
                (["--test", "--test_coverage_exclude", "--test-concurrency=99", "file.js"],
                    ["--test", f"--test-concurrency={cap}", "--test_coverage_exclude", "--test-concurrency=99", "file.js"]),
                (["--env-file", ".env", "--test", "file.js"],
                    ["--env-file", ".env", "--test", f"--test-concurrency={cap}", "file.js"]),
                (["--test", "--test-name-pattern", "--test-concurrency=99", "file.js"],
                    ["--test", f"--test-concurrency={cap}", "--test-name-pattern", "--test-concurrency=99", "file.js"]),
                (["--test", "--test-reporter", "spec", "--test-concurrency=1", "file.js"],
                    ["--test", "--test-reporter", "spec", "--test-concurrency=1", "file.js"]),
                (["--test", "--", "--test-concurrency=99"],
                    ["--test", f"--test-concurrency={cap}", "--", "--test-concurrency=99"]),
                (["--require", "--test", "script.js"], ["--require", "--test", "script.js"]),
                (["--eval=process.exit(0)", "--test"], ["--eval=process.exit(0)", "--test"]),
                (["--test", "file.js"], ["--test", f"--test-concurrency={cap}", "file.js"]),
                (["--test", "--test-concurrency=1", "file.js"], ["--test", "--test-concurrency=1", "file.js"]),
                (["--test-concurrency=99", "--test", "file.js"], [f"--test-concurrency={cap}", "--test", "file.js"]),
                (["--test-concurrency", "1", "--test", "file.js"], ["--test-concurrency", "1", "--test", "file.js"]),
                (["--test", "--test-concurrency", "2", "file.js"], ["--test", "--test-concurrency", str(cap), "file.js"]),
                (["--test", "file.js", "--test-concurrency=99"], ["--test", f"--test-concurrency={cap}", "file.js", "--test-concurrency=99"]),
                (["script.js", "--test"], ["script.js", "--test"]),
                (["-e", "console.log('hello')", "--test"], ["-e", "console.log('hello')", "--test"]),
                (["-r", "setup.js", "--test", "file.js"], ["-r", "setup.js", "--test", f"--test-concurrency={cap}", "file.js"])]
            result = self.call("run", "--class", "exclusive", "--", sys.executable, str(driver),
                adapter, json.dumps([argv for argv, _ in cases]))
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual([json.loads(line) for line in result.stdout.splitlines()], [expected for _, expected in cases])
            for argv, expected in cases[:2]:
                result = self.call("run", "--class", "test", "--", str(node), *argv)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(json.loads(result.stdout)[0], expected)

    def test_plain_node_passthrough_preserves_exit_and_signal_without_owner(self):
        fake = self.root / "plain-node-bin"
        fake.mkdir()
        node = fake / "node"
        node.write_text("#!" + sys.executable + '''
import json, os, sys, time
print(json.dumps([sys.argv[1:], os.getpid()]), flush=True)
if sys.argv[1:] == ["sleep.js"]:
    time.sleep(30)
sys.exit(23)
''')
        node.chmod(0o700)
        adapters = self.root / "plain-node-adapters"
        result = self.call("prepare", "--directory", str(adapters), "--worktree", str(ROOT),
            "--task", "plain-node", "--account-label", "default", "--", "true",
            env=dict(os.environ, PATH=str(fake) + os.pathsep + os.environ["PATH"]))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.stop()
        adapter = str(adapters / "bin/node")
        child = subprocess.Popen([adapter, "script.js", "arg"], text=True, stdout=subprocess.PIPE)
        self.children.append(child)
        out, _ = child.communicate(timeout=10)
        self.assertEqual(child.returncode, 23)
        self.assertEqual(json.loads(out), [["script.js", "arg"], child.pid])
        child = subprocess.Popen([adapter, "sleep.js"], text=True, stdout=subprocess.PIPE)
        self.children.append(child)
        self.assertEqual(json.loads(child.stdout.readline()), [["sleep.js"], child.pid])
        child.terminate()
        child.communicate(timeout=10)
        self.assertEqual(child.returncode, -signal.SIGTERM)

    @unittest.skipUnless(shutil.which("npm") and shutil.which("node"), "npm and node required")
    def test_real_npm_node_tests_run_one_file_at_a_time(self):
        self.write("package.json", {"scripts": {"test": "node --test --test-concurrency=99 first.cjs second.cjs"}})
        probe = '''const fs = require('node:fs');
fs.mkdirSync('active-test');
setTimeout(() => fs.rmdirSync('active-test'), 300);
'''
        for name in ("first.cjs", "second.cjs"):
            (self.root / name).write_text(probe)
        adapters = self.root / "real-adapters"
        result = self.call("prepare", "--directory", str(adapters), "--worktree", str(ROOT),
            "--task", "real-npm", "--account-label", "default", "--", "true")
        self.assertEqual(result.returncode, 0, result.stderr)
        env = dict(os.environ, PATH=str(adapters / "bin") + os.pathsep + os.environ["PATH"])
        for argv in (["run", "test"], ["test"]):
            with self.subTest(argv=argv):
                result = self.call("run", "--class", "exclusive", "--", shutil.which("npm"), *argv,
                    cwd=self.root, env=env)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertFalse((self.root / "active-test").exists())

    @unittest.skipUnless(shutil.which("npm") and shutil.which("node"), "npm and node required")
    def test_direct_npm_node_tests_cap_new_and_inherited_leases_with_ordinary_path(self):
        probe = "const fs = require('node:fs'); fs.mkdirSync('active-test'); setTimeout(() => fs.rmdirSync('active-test'), 300);"
        for name in ("first.cjs", "second.cjs"):
            (self.root / name).write_text(probe)
        for options in ("--test-concurrency=99", "--test_concurrency=99",
                "--experimental-test-coverage --test-coverage-exclude fixtures/** --test-concurrency=99"):
            self.write("package.json", {"scripts": {"test": "node --test " + options + " first.cjs second.cjs"}})
            for inherited in (False, True):
                with self.subTest(options=options, inherited=inherited):
                    command = [shutil.which("npm"), "test"]
                    if inherited:
                        command = ["/bin/sh", "-c", 'exec "$@"', "nested", CLI, "--config", str(self.root / "config.json"),
                            "run", "--class", "test", "--", *command]
                    result = self.call("run", "--class", "test", "--", *command, cwd=self.root,
                        env=dict(os.environ, FM_RESOURCE_TEST_HEARTBEAT_INTERVAL="0.05"))
                    self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                    self.assertFalse((self.root / "active-test").exists())

    def test_registered_check_emits_stuck_and_overdue_hold_once(self):
        state = self.root / "home-state"
        state.mkdir(mode=0o755)
        state.chmod(0o755)
        result = self.call("register-check", "--directory", str(state))
        self.assertEqual(result.returncode, 0, result.stderr)
        check = state / "host-budget.check.sh"
        self.assertTrue((state / "host-budget.check-trust").is_file())
        def poll():
            result = subprocess.run([str(check)], text=True, capture_output=True, timeout=5)
            self.assertEqual(result.returncode, 0, result.stderr)
            return result.stdout.splitlines()
        first = poll()
        self.assertEqual(first, [])
        self.assertEqual(poll(), [])
        sample = copy.deepcopy(SAMPLE)
        sample["thermalState"] = "serious"
        self.write("input.json", sample)
        wait_for(lambda: "serious" in self.status()["reason"])
        self.assertEqual(poll(), [])
        token, state_name = self.acquire("test", task="held-job")
        self.assertEqual(state_name, "queued")
        (self.root / "clock").write_text("722")
        wait_for(lambda: any(q.get("stuckNotified") for q in self.status()["queue"]))
        lines = wait_for(poll)
        self.assertEqual(len(lines), 2)
        self.assertTrue(any("host-budget-stuck" in line and token in line for line in lines))
        self.assertTrue(any("host-budget-transition" in line and "serious" in line for line in lines))
        for line in lines:
            stamp = datetime.datetime.fromisoformat(line.split()[0].replace("Z", "+00:00"))
            self.assertEqual(stamp.tzinfo, datetime.timezone.utc)
        self.assertEqual(poll(), [])
        self.assertEqual(state.stat().st_mode & 0o777, 0o755)
        for name, mode in (("host-budget.check.sh", 0o700), ("host-budget.check-trust", 0o600),
                (".host-budget-cursor", 0o600), (".host-budget-cursor.lock", 0o600)):
            self.assertEqual((state / name).stat().st_mode & 0o777, mode)

    def test_transition_filter_accepts_legacy_alarms_and_only_overdue_holds(self):
        self.stop()
        path = self.root / "state/transitions.jsonl"
        records = [
            {"event": "host-budget-stuck", "reason": "legacy stuck"},
            {"event": "host-budget-long-held", "reason": "legacy lease"},
            {"event": "host-budget-transition", "reason": "legacy hold"},
            {"event": "host-budget-transition", "reason": "ready"},
            {"event": "host-budget-transition", "reason": "short hold", "heldSeconds": 599},
            {"event": "host-budget-transition", "reason": "boundary hold", "heldSeconds": 600},
            {"event": "host-budget-transition", "reason": "overdue hold", "heldSeconds": 601},
            {"event": "host-budget-capacity-relaxed", "reason": "capacity change"},
        ]
        path.write_text("".join(json.dumps(row) + "\n" for row in records))
        self.assertEqual(self.poll_transitions(), ["host-budget-stuck: legacy stuck",
            "host-budget-long-held: legacy lease", "host-budget-transition: held=601s: overdue hold"])
        self.assertEqual(self.poll_transitions(), [])
        self.assertEqual(json.loads((self.root / "cursor").read_text()), path.stat().st_size)

    def test_new_cursor_starts_at_end_and_preserves_partial_record(self):
        self.stop()
        path = self.root / "state/transitions.jsonl"
        old = json.dumps({"event": "host-budget-stuck", "reason": "old alarm"}) + "\n"
        new = json.dumps({"event": "host-budget-stuck", "reason": "new alarm"}) + "\n"
        path.write_text(old + new[:20])
        cursor = self.root / "cursor"
        result = self.call("transitions", "--cursor", str(cursor), "--start-at-end")
        self.assertEqual((result.returncode, result.stdout), (0, ""), result.stderr)
        self.assertEqual(json.loads(cursor.read_text()), len(old.encode()))
        self.assertEqual(self.poll_transitions(), [])
        with path.open("a") as stream:
            stream.write(new[20:])
        self.assertEqual(self.poll_transitions(), ["host-budget-stuck: new alarm"])
        position = cursor.read_bytes()
        result = self.call("transitions", "--cursor", str(cursor), "--start-at-end")
        self.assertEqual(result.returncode, 75)
        self.assertEqual(cursor.read_bytes(), position)
        path.unlink()
        result = self.call("transitions", "--cursor", str(self.root / "new-cursor"), "--start-at-end")
        self.assertEqual((result.returncode, result.stdout), (0, ""), result.stderr)
        self.assertEqual(json.loads((self.root / "new-cursor").read_text()), 0)

    def test_transition_log_and_stdout_have_matching_utc_timestamps(self):
        self.stop()
        rows = [json.loads(line) for line in (self.root / "state/transitions.jsonl").read_text().splitlines()]
        self.assertGreaterEqual(len(rows), 2)
        self.log.seek(0)
        self.assertEqual([json.loads(line) for line in self.log.read().splitlines()], rows)
        for row in rows:
            self.assertTrue(row["timestamp"].endswith("Z"))
            stamp = datetime.datetime.fromisoformat(row["timestamp"].replace("Z", "+00:00"))
            self.assertEqual(stamp.tzinfo, datetime.timezone.utc)
            self.assertLess(abs(stamp.timestamp() - time.time()), 60)

    def test_quarantine_changes_do_not_record_transitions_or_reset_hold(self):
        token, rows, _ = self.held_fixture(kind="browser")
        sample = copy.deepcopy(SAMPLE)
        sample["memory"]["pressure"] = "warning"
        self.write("input.json", sample)
        wait_for(lambda: self.status()["reason"] == resource.MEMORY_WARNING)
        path = self.root / "state/transitions.jsonl"
        before = path.read_bytes()
        rows[900002]["start"] = "unverified"
        self.write("process-table.json", rows)
        wait_for(lambda: self.status()["leases"][token].get("quarantined"))
        self.assertEqual(path.read_bytes(), before)
        # The unverified group disappears while policy inputs stay identical.
        del rows[900002]
        self.write("process-table.json", rows)
        wait_for(lambda: token not in self.status()["leases"])
        self.assertEqual(path.read_bytes(), before)
        self.assertEqual(self.poll_transitions(), [])
        (self.root / "clock").write_text("722")
        lines = wait_for(lambda: self.poll_transitions())
        self.assertEqual(len(lines), 1)
        self.assertIn(resource.MEMORY_WARNING, lines[0])
        self.assertEqual(self.poll_transitions(), [])
        # A new reason in a continuous hold is still overdue.
        sample["lidClosed"] = True
        self.write("input.json", sample)
        wait_for(lambda: "lid" in self.status()["reason"])
        self.assertEqual(len(self.poll_transitions()), 1)
        # Ready ends the episode; a later short hold is quiet again.
        self.write("input.json", SAMPLE)
        wait_for(lambda: "recovery hysteresis" in self.status()["reason"])
        self.poll_transitions()
        (self.root / "clock").write_text("843")
        wait_for(lambda: self.status()["reason"] == "ready")
        self.assertEqual(self.poll_transitions(), [])
        self.write("input.json", sample)
        wait_for(lambda: "lid" in self.status()["reason"])
        self.assertEqual(self.poll_transitions(), [])

    def test_read_only_package_queries_bypass_compute_veto(self):
        sample = copy.deepcopy(SAMPLE)
        sample["thermalState"] = "serious"
        self.write("input.json", sample)
        wait_for(lambda: "serious" in self.status()["reason"])
        fake = self.root / "packagebin"
        fake.mkdir()
        for name in ("npm", "pnpm", "yarn"):
            tool = fake / name
            tool.write_text('#!/bin/sh\nprintf "query:%s" "$*"\n')
            tool.chmod(0o700)
        directory = self.root / "package-adapters"
        result = self.call("prepare", "--directory", str(directory), "--worktree", str(ROOT),
            "--task", "queries", "--account-label", "default", "--", "true",
            env=dict(os.environ, PATH=str(fake) + os.pathsep + os.environ["PATH"]))
        self.assertEqual(result.returncode, 0, result.stderr)
        for name in ("npm", "pnpm", "yarn"):
            queries = ["info", "list", "outdated", "help", "--version", "--help"]
            if name != "yarn":
                queries += ["view", "ls", "version"]
            for query in queries:
                argv = [query] if query in ("version", "--version", "--help", "help") else [query, "package"]
                with self.subTest(name=name, argv=argv):
                    result = subprocess.run([str(directory / "bin" / name), *argv],
                        capture_output=True, text=True, timeout=5)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertEqual(result.stdout, "query:" + " ".join(argv))
        self.assertFalse(self.status()["leases"])
        self.assertFalse(self.status()["queue"])
        self.stop()
        for name, argv in (("npm", ["version", "patch"]), ("pnpm", ["run", "test"]),
                ("yarn", ["version"]), ("yarn", ["build"])):
            child = subprocess.Popen([str(directory / "bin" / name), *argv],
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
            self.children.append(child)
            time.sleep(2.2)
            self.assertIsNone(child.poll(), "mutating work must wait for owner recovery")
            child.terminate()
            output, errors = child.communicate(timeout=6)
            self.assertEqual(child.returncode, 130, errors)
            self.assertNotIn("query:", output)

    def test_unrequested_runner_settings_are_preserved(self):
        keys = ("RAYON_NUM_THREADS", "CARGO_BUILD_JOBS", "CMAKE_BUILD_PARALLEL_LEVEL",
            "OMP_NUM_THREADS", "GOMAXPROCS")
        probe = "import json,os; print(json.dumps({k:os.environ.get(k) for k in " + repr(keys) + "}))"
        for inherited in (False, True):
            for configured in (False, True):
                with self.subTest(inherited=inherited, configured=configured):
                    env = os.environ.copy()
                    env["FM_RESOURCE_TEST_HEARTBEAT_INTERVAL"] = "0.05"
                    for key in keys:
                        env.pop(key, None)
                    if configured:
                        env.update({key: "7" for key in keys})
                    command = [sys.executable, "-c", probe]
                    if inherited:
                        command = [CLI, "--config", str(self.root / "config.json"),
                            "run", "--class", "test", "--", *command]
                    result = self.call("run", "--class", "exclusive", "--", *command, env=env)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertEqual(json.loads(result.stdout), {key: "7" if configured else None for key in keys})

    def test_interactive_launch_preserves_foreground_and_interrupts(self):
        probe = self.root / "terminal-probe.py"
        probe.write_text('''import json, os, signal, sys
signal.signal(signal.SIGINT, lambda *_: print("INTERRUPTED", flush=True))
print("PROBE:" + json.dumps([os.getpid(), os.getpgrp(), os.tcgetpgrp(0)]), flush=True)
for line in sys.stdin:
    if line.strip() == "exit":
        break
print("EXITED", flush=True)
''')
        for kind in ("worker", "test"):
            with self.subTest(kind=kind):
                command = [CLI, "--config", str(self.root / "config.json"), "run", "--class", kind,
                    "--", sys.executable, str(probe)]
                after = "import os; print('RESTORED:' + str(os.getpgrp() == os.tcgetpgrp(0)), flush=True)"
                script = shlex.join(command) + "; " + shlex.join([sys.executable, "-c", after])
                pid, master = pty.fork()
                if pid == 0:
                    os.execv("/bin/sh", ["/bin/sh", "-c", script])
                output = bytearray()
                def read_until(marker):
                    def received():
                        if select.select([master], [], [], 0.05)[0]:
                            try:
                                output.extend(os.read(master, 65536))
                            except OSError:
                                pass
                        return marker in output
                    try:
                        wait_for(received)
                    except AssertionError:
                        self.fail(f"missing {marker!r}; terminal output: {bytes(output)!r}; owner: {self.status()!r}")
                try:
                    read_until(b"PROBE:")
                    read_until(b"]")
                    record = bytes(output).split(b"PROBE:", 1)[1].splitlines()[0]
                    child_pid, group, foreground = json.loads(record)
                    self.assertEqual(child_pid, group)
                    self.assertEqual(group, foreground)
                    self.assertNotEqual(group, pid)
                    self.assertTrue(any(l.get("group", {}).get("pid") == group
                        for l in self.status()["leases"].values()))
                    os.write(master, b"\x03")
                    read_until(b"INTERRUPTED")
                    self.assertTrue(self.status()["leases"])
                    os.write(master, b"exit\n")
                    read_until(b"EXITED")
                    read_until(b"RESTORED:True")
                    ended, status = os.waitpid(pid, 0)
                    self.assertEqual(ended, pid)
                    self.assertEqual(os.waitstatus_to_exitcode(status), 0)
                    pid = None
                    self.assertFalse(self.status()["leases"])
                finally:
                    if pid is not None:
                        os.kill(pid, signal.SIGKILL)
                        os.waitpid(pid, 0)
                    os.close(master)


class PowerLogTests(unittest.TestCase):
    """Deterministic wake/boot clocks and pmset failures, using only lab state."""

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="fm-power-log-", dir="/tmp")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        self.now = datetime.datetime.fromisoformat("2026-11-10T22:51:55-05:00").timestamp()
        self.up = 1000
        self.boot = "lab-boot"
        self.sequence = 1
        self.instance = "lab-monitor"
        config = {"schemaVersion": 1, "stateDirectory": str(self.root / "state"),
            "socketPath": str(self.root / "socket/owner"), "monitorPath": str(self.root / "monitor.json")}
        (self.root / "config.json").write_text(json.dumps(config))
        _, self.config, self.digest = resource.load_config(str(self.root / "config.json"))
        reader = resource.thermal_sleep_log
        self.reader = reader
        patches = (
            mock.patch.object(resource, "time", types.SimpleNamespace(time=lambda: self.now, monotonic=lambda: self.up,
                strftime=time.strftime, gmtime=time.gmtime)),
            mock.patch.object(resource, "uptime", lambda: self.up),
            mock.patch.object(resource, "boot_id", lambda: self.boot),
            mock.patch.object(resource, "process_table", lambda: {}),
            mock.patch.object(resource, "thermal_sleep_log", lambda since, until: reader(since, until, platform="darwin")),
        )
        for patch in patches:
            patch.start()
            self.addCleanup(patch.stop)
        patch = mock.patch.object(resource.subprocess, "run", return_value=subprocess.CompletedProcess([], 0, "", ""))
        self.command = patch.start()
        self.addCleanup(patch.stop)
        self.owner = resource.Budget(self.config, self.digest, power_log_reader=resource.thermal_sleep_log)
        self.addCleanup(lambda: self.owner.lock.close())
        self.tick()

    def tick(self, **changes):
        sample = dict(copy.deepcopy(SAMPLE), timestamp=self.now, uptimeSeconds=self.up,
            bootSessionUUID=self.boot, instanceUUID=self.instance, sequence=self.sequence, **changes)
        (self.root / "monitor.json").write_text(json.dumps(sample))
        self.owner.tick()
        return self.owner.handle({"op": "status", "configDigest": self.digest})

    def log(self, output):
        self.command.return_value = subprocess.CompletedProcess([], 0, output, "")

    def test_wall_gap_replays_emergency_but_normal_ticks_do_not_read_log(self):
        self.now += 2
        self.up += 2
        self.sequence += 1
        self.tick()
        self.command.assert_not_called()
        self.log("2026-11-10 22:52:15 -0500 Sleep Entering Sleep state due to 'Thermal Emergency Sleep'")
        self.now += 60
        state = self.tick(thermalState="serious")
        self.assertIsNotNone(state["emergency"])
        self.assertEqual(state["availableHeavySlots"], 0)
        self.assertIn("22:52:15 -0500", state["emergency"]["cause"])
        self.command.assert_called_once_with(("/usr/bin/pmset", "-g", "log"),
            capture_output=True, text=True, timeout=3, check=True)

    def test_restart_and_boot_gap_use_durable_cursor(self):
        self.owner.lock.close()
        self.now += 60
        self.boot = "next-lab-boot"
        self.up = 1
        self.log("2026-11-11 03:52:15 +0000 Sleep Thermal Emergency Sleep")
        self.owner = resource.Budget(self.config, self.digest, power_log_reader=resource.thermal_sleep_log)
        self.assertIsNotNone(self.tick()["emergency"])

    def test_monitor_restart_and_sequence_regression_check_log(self):
        self.instance = "new-monitor"
        self.now += 2
        self.up += 2
        self.tick()
        self.assertEqual(self.command.call_count, 1)
        self.sequence = 0
        self.now += 2
        self.up += 2
        self.tick()
        self.assertEqual(self.command.call_count, 2)
        self.sequence += 20
        self.now += 2
        self.up += 2
        self.tick()
        self.assertEqual(self.command.call_count, 3)

    def test_stale_monitor_gap_uses_last_observation(self):
        self.log("2026-11-10 22:52:15 -0500 Sleep Thermal Emergency Sleep")
        # Owner keeps ticking while its monitor is unavailable.
        for _ in range(30):
            self.now += 2
            self.up += 2
            (self.root / "monitor.json").write_text("{")
            self.owner.tick()
        self.command.assert_not_called()
        self.assertIsNotNone(self.tick()["emergency"])

    def test_missing_monitor_on_wake_still_latches(self):
        self.log("2026-11-10 22:52:15 -0500 Sleep Thermal Emergency Sleep")
        self.now += 60
        (self.root / "monitor.json").unlink()
        self.owner.tick()
        self.assertIsNotNone(self.owner.handle({"op": "status", "configDigest": self.digest})["emergency"])
        self.assertTrue(self.owner.policy()[1])
        self.owner.handle({"op": "clear-emergency", "configDigest": self.digest,
            "evidence": "inspected simulated emergency sleep"})
        self.now += 2
        self.up += 2
        self.assertIsNone(self.tick()["emergency"])

    def test_fractional_sample_second_is_checked_and_consumed(self):
        self.now += 0.2
        self.up += 0.2
        self.tick()
        self.log("2026-11-10 22:51:55 -0500 Sleep Thermal Emergency Sleep")
        self.now += 60
        self.assertIsNotNone(self.tick()["emergency"])
        self.owner.handle({"op": "clear-emergency", "configDigest": self.digest,
            "evidence": "inspected simulated emergency sleep"})
        for _ in range(2):
            self.now += 60
            self.assertIsNone(self.tick()["emergency"])

    def test_successful_check_keeps_its_fractional_second_in_scope(self):
        self.now += 60.2
        self.tick()
        self.command.assert_called_once()
        stamp = datetime.datetime.fromtimestamp(self.now, datetime.timezone.utc).strftime("%Y-%m-%d %H:%M:%S +0000")
        self.log(stamp + " Sleep Thermal Emergency Sleep")
        self.now += 60
        self.assertIsNotNone(self.tick()["emergency"])

    def test_failed_history_retries_original_interval_after_restart(self):
        self.command.side_effect = subprocess.TimeoutExpired("pmset", 3)
        self.now += 60
        self.assertIsNone(self.tick()["emergency"])
        calls = self.command.call_count
        self.owner.lock.close()
        self.owner = resource.Budget(self.config, self.digest, power_log_reader=resource.thermal_sleep_log)
        for _ in range(4):
            self.now += 2
            self.up += 2
            self.assertIsNone(self.tick()["emergency"])
        self.assertEqual(self.command.call_count, calls)
        self.command.side_effect = None
        self.log("2026-11-10 22:52:15 -0500 Sleep Thermal Emergency Sleep")
        self.now += 2
        self.up += 2
        self.assertIsNotNone(self.tick()["emergency"])
        self.assertEqual(self.command.call_count, calls + 1)

    def test_timeout_missing_command_and_failure_are_visible_without_latch(self):
        for error in (subprocess.TimeoutExpired("pmset", 3), FileNotFoundError(),
                subprocess.CalledProcessError(1, "pmset")):
            with self.subTest(error=type(error).__name__):
                self.command.side_effect = error
                self.now += 60
                state = self.tick()
                self.assertIsNone(state["emergency"])
                self.assertEqual(state["powerLogCheck"]["state"], "unavailable")
                self.assertEqual(state["powerLogCheck"]["error"], type(error).__name__)

    def test_old_future_malformed_and_unrelated_entries_are_ignored(self):
        self.log("\n".join((
            "2026-11-10 22:51:54 -0500 Sleep Thermal Emergency Sleep",
            "2026-11-10 23:52:15 -0500 Sleep Thermal Emergency Sleep",
            "2026-99-10 22:52:15 -0500 Sleep Thermal Emergency Sleep",
            "Ignored DarkWake thermal emergency signal",
            "2026-11-10 22:52:15 -0500 Sleep Clamshell Sleep")))
        self.now += 60
        self.assertIsNone(self.tick()["emergency"])

    def test_linux_never_invokes_injected_command(self):
        with mock.patch.object(resource.sys, "platform", "linux"):
            self.assertEqual(self.reader(0, self.now, command=["must-not-run"]), {"state": "unsupported"})
            self.command.assert_not_called()
            self.owner.lock.close()
            self.owner = resource.Budget(self.config, self.digest)
            self.now += 60
            self.tick()
            self.command.assert_not_called()

    def test_monitor_flag_remains_a_latch_and_updates_visible_telemetry(self):
        state = self.tick(thermalEmergencySleep=True)
        self.assertIsNotNone(state["emergency"])
        self.assertTrue(self.owner.policy()[1])
        state = self.tick(thermalState="fair")
        self.assertEqual(state["telemetry"]["thermalState"], "fair")
        self.assertEqual(state["availableHeavySlots"], 0)
        self.command.assert_not_called()

    def test_timestamp_without_offset_uses_local_timezone(self):
        local = datetime.datetime.fromtimestamp(self.now + 20).strftime("%Y-%m-%d %H:%M:%S")
        self.log(local + " Sleep Thermal Emergency Sleep")
        self.now += 60
        self.assertIsNotNone(self.tick()["emergency"])


class ClosedLidPolicyTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="fm-lid-", dir="/tmp")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        self.clock = 1000.0
        self.sample = copy.deepcopy(SAMPLE)
        self.sample.update(lidClosed=True, bootSessionUUID="fixture-boot", sequence=0)
        self.sample["power"].update(source="ac", adapterWatts=60)
        config = {"schemaVersion": 1, "stateDirectory": str(self.root / "state"),
            "socketPath": str(self.root / "socket" / "owner"),
            "monitorPath": str(self.root / "monitor.json"), "graceSeconds": 5}
        (self.root / "config.json").write_text(json.dumps(config))
        for name, replacement in (("boot_id", lambda: "fixture-boot"),
                ("uptime", lambda: self.clock), ("process_table", lambda: {})):
            patch = mock.patch.object(resource, name, replacement)
            patch.start()
            self.addCleanup(patch.stop)
        patch = mock.patch.object(resource, "time", mock.Mock(
            time=lambda: self.clock, monotonic=lambda: self.clock))
        patch.start()
        self.addCleanup(patch.stop)
        _, config, digest = resource.load_config(str(self.root / "config.json"))
        self.budget = resource.Budget(config, digest)
        self.addCleanup(self.budget.lock.close)
        # Policy and tick run unchanged with controlled clocks and telemetry;
        # reconciliation, signalling and transition reporting are mocked.
        self.budget.reconcile = mock.Mock()
        self.budget.signal_lease = mock.Mock()
        self.budget.event = mock.Mock()
        self.tick()
        self.tick(120)
        self.assertEqual(self.budget.reason, "ready")
        self.heavy = {"class": "test", "memoryMiB": 1024}
        self.worker = {"class": "worker", "memoryMiB": 256}
        self.budget.data["leases"] = {"heavy": self.heavy, "worker": self.worker}

    def tick(self, advance=0):
        self.clock += advance
        self.sample.update(timestamp=self.clock, uptimeSeconds=self.clock,
            sequence=self.sample["sequence"] + 1)
        # Simulate intervening fresh owner observations when advancing recovery time.
        if advance > 10:
            self.budget.last_wall = self.clock
            self.budget.last_uptime = self.clock
            self.budget.battery_last_wall = self.clock
            self.budget.battery_last_uptime = self.clock
        (self.root / "monitor.json").write_text(json.dumps(self.sample))
        self.budget.tick()

    def assert_cancel_grace(self):
        self.assertEqual(self.heavy["cancelAt"], self.clock)
        self.assertNotIn("cancelAt", self.worker)
        self.budget.signal_lease.assert_called_with(self.heavy, signal.SIGTERM)
        self.tick(4.99)
        self.budget.signal_lease.assert_called_with(self.heavy, signal.SIGTERM)
        self.tick(0.01)
        self.budget.signal_lease.assert_called_with(self.heavy, signal.SIGKILL)
        self.assertTrue(all(call.args[0] is self.heavy
            for call in self.budget.signal_lease.call_args_list))

    def test_unplug_closed_lid_cancels_with_normal_grace(self):
        self.sample["power"].update(source="battery", adapterWatts=None)
        self.tick()
        self.assertEqual(self.budget.reason, "portable lid is closed or unknown")
        self.assert_cancel_grace()

    def test_closed_lid_ups_cancels_with_normal_grace(self):
        self.sample["power"].update(source="ups", adapterWatts=None)
        self.tick()
        self.assert_cancel_grace()

    def test_closed_lid_draining_ac_cancels_with_normal_grace(self):
        self.sample["power"]["batteryPercent"] -= 1
        self.tick()
        self.assertTrue(self.budget.portable)
        self.assert_cancel_grace()

    def test_stable_ac_recovers_after_discharge(self):
        self.sample["power"]["batteryPercent"] -= 1
        self.tick()
        self.assertTrue(self.budget.portable)
        for _ in range(100):
            self.tick(2)
        self.assertFalse(self.budget.portable)
        self.assertEqual(self.budget.reason, "ready")

    def test_observation_gap_discards_old_charge(self):
        self.clock += 3600
        self.sample["power"]["batteryPercent"] -= 1
        self.tick()
        self.assertNotIn("cancelAt", self.heavy)
        self.assertFalse(self.budget.portable)
        self.assertTrue(self.budget.reason.startswith("recovery hysteresis"))
        self.tick(2)
        self.assertNotIn("cancelAt", self.heavy)

    def test_adapter_reading_failure_preserves_discharge_history(self):
        self.sample["power"]["adapterWatts"] = None
        self.sample["power"]["batteryPercent"] -= 1
        self.sample["unavailable"] = ["power.adapterWatts"]
        self.tick(2)
        self.assertIn("cancelAt", self.heavy)
        self.assertNotIn("cancelAt", self.worker)
        self.sample["power"]["adapterWatts"] = 60
        self.sample["unavailable"] = []
        self.tick(2)
        self.assertTrue(self.budget.portable)
        self.assertEqual(self.budget.reason, "portable lid is closed or unknown")

    def test_source_reading_failure_preserves_discharge_history(self):
        for source in (None, "unknown", "missing", "flagged"):
            with self.subTest(source=source):
                self.sample["power"]["batteryPercent"] = 80
                self.sample["power"]["source"] = "ac"
                self.sample["unavailable"] = []
                self.tick(2)
                self.sample["power"]["batteryPercent"] = 79
                if source == "missing":
                    del self.sample["power"]["source"]
                elif source == "flagged":
                    self.sample["unavailable"] = ["power.source"]
                else:
                    self.sample["power"]["source"] = source
                self.tick(2)
                self.sample["power"]["source"] = "ac"
                self.sample["unavailable"] = []
                self.heavy.pop("cancelAt", None)
                self.tick(2)
                self.assertIn("cancelAt", self.heavy)
                self.assertTrue(self.budget.portable)
                self.assertEqual(self.budget.reason, "portable lid is closed or unknown")

    def test_regressed_sequence_preserves_critical_stops(self):
        for field in ("thermalState", "memory"):
            for tracker in ("monitor", "battery"):
                with self.subTest(field=field, tracker=tracker):
                    self.budget.data["emergency"] = None
                    self.heavy.pop("cancelAt", None)
                    self.sample["thermalState"] = "nominal"
                    self.sample["memory"]["pressure"] = "normal"
                    if field == "thermalState":
                        self.sample[field] = "critical"
                    else:
                        self.sample[field]["pressure"] = "critical"
                    next_sequence = self.sample["sequence"] + 1
                    if tracker == "monitor":
                        self.budget.last_sequence = next_sequence + 1
                    else:
                        self.budget.last_sequence = next_sequence
                        self.budget.battery_sample_id = (self.sample["instanceUUID"], next_sequence + 1)
                    self.tick(2)
                    self.assertIn("cancelAt", self.heavy)
                    self.assertNotIn("cancelAt", self.worker)
                    if field == "thermalState":
                        self.assertIsNotNone(self.budget.data["emergency"])
                    else:
                        self.assertEqual(self.budget.reason, "monitor sequence regressed")

    def test_unplug_cancels_despite_unrelated_missing_readings(self):
        for field in ("thermalState", "memory", "batteryPercent", "isCharging", "unavailable"):
            with self.subTest(field=field):
                sample = copy.deepcopy(self.sample)
                self.sample["power"].update(source="battery", adapterWatts=None)
                if field == "unavailable":
                    self.sample[field] = ["memory.pressure"]
                elif field in ("batteryPercent", "isCharging"):
                    del self.sample["power"][field]
                else:
                    del self.sample[field]
                self.heavy.pop("cancelAt", None)
                self.tick()
                self.assertIn("cancelAt", self.heavy)
                self.assertNotIn("cancelAt", self.worker)
                self.sample = sample

    def test_malformed_containers_hold_without_masking_safety(self):
        for field in ("memory", "power"):
            for malformed in ("invalid", ["invalid"], None, 1, []):
                for hazard in ("none", "thermal", "independent"):
                    with self.subTest(field=field, malformed=malformed, hazard=hazard):
                        sample = copy.deepcopy(self.sample)
                        self.budget.data["emergency"] = None
                        self.heavy.pop("cancelAt", None)
                        self.sample[field] = malformed
                        if hazard == "thermal":
                            self.sample["thermalState"] = "critical"
                        elif hazard == "independent":
                            if field == "memory":
                                self.sample["power"].update(source="battery", adapterWatts=None)
                            else:
                                self.sample["memory"]["pressure"] = "critical"
                        self.tick(2)
                        self.assertNotEqual(self.budget.reason, "ready")
                        self.assertEqual("cancelAt" in self.heavy, hazard != "none")
                        self.assertNotIn("cancelAt", self.worker)
                        if hazard == "thermal":
                            self.assertIsNotNone(self.budget.data["emergency"])
                        sample["sequence"] = self.sample["sequence"]
                        self.sample = sample

    def test_malformed_availability_holds_and_preserves_stops(self):
        for unavailable in (None, 1, "invalid", {}, [1], ["memory.pressure", None]):
            for hazard in ("none", "battery", "ups", "thermal", "memory"):
                with self.subTest(unavailable=unavailable, hazard=hazard):
                    self.budget.data["emergency"] = None
                    self.heavy.pop("cancelAt", None)
                    self.sample["unavailable"] = unavailable
                    self.sample["thermalState"] = "critical" if hazard == "thermal" else "nominal"
                    self.sample["memory"]["pressure"] = "critical" if hazard == "memory" else "normal"
                    self.sample["power"]["source"] = hazard if hazard in ("battery", "ups") else "ac"
                    self.tick(2)
                    self.assertNotEqual(self.budget.reason, "ready")
                    self.assertEqual("cancelAt" in self.heavy, hazard != "none")
                    self.assertNotIn("cancelAt", self.worker)

    def test_invalid_sequence_does_not_mask_unplug(self):
        self.sample["power"]["source"] = "battery"
        self.sample["sequence"] = "invalid"
        self.sample.update(timestamp=self.clock, uptimeSeconds=self.clock)
        (self.root / "monitor.json").write_text(json.dumps(self.sample))
        self.budget.tick()
        self.assertIn("cancelAt", self.heavy)
        self.assertEqual(self.budget.reason, "monitor sequence is unavailable")

    def test_unplug_with_serious_thermal_still_cancels(self):
        self.sample["power"].update(source="battery", adapterWatts=None)
        self.sample["thermalState"] = "serious"
        self.tick()
        self.assert_cancel_grace()

    def test_closed_lid_ac_serious_thermal_holds_without_cancelling(self):
        self.sample["thermalState"] = "serious"
        self.tick()
        self.assertIn("thermal=serious", self.budget.reason)
        self.assertTrue(self.budget.thermal_hold)
        self.assertNotIn("cancelAt", self.heavy)
        self.budget.signal_lease.assert_not_called()

    def test_closed_lid_ac_critical_thermal_cancels_and_latches(self):
        self.sample["thermalState"] = "critical"
        self.tick()
        self.assertIn("persistent emergency latch", self.budget.reason)
        self.assertTrue(self.budget.data["emergency"])
        self.assert_cancel_grace()

    def test_closed_lid_ac_critical_memory_cancels(self):
        self.sample["memory"]["pressure"] = "critical"
        self.tick()
        self.assertIn("memory=critical", self.budget.reason)
        self.assert_cancel_grace()


class LevelPolicyTests(unittest.TestCase):
    """Mocked readings exercise the policy and owner API without a host monitor."""
    def setUp(self):
        self.now = 1000
        self.sample = copy.deepcopy(SAMPLE)
        self.sample["power"].update(source="ac", adapterWatts=94, isCharging=True)
        self.policy = resource.AdmissionPolicy({"maxHeavyJobs": 2, "fullLevelEnabled": True})

    def observe(self, seconds=0, **changes):
        self.sample.update(changes)
        end = self.now + seconds
        # Continuous 2-second observation, not a fictional jump across a gap.
        for t in range(self.now, end + 1, 2):
            sample = dict(self.sample, timestamp=t, uptimeSeconds=t, sequence=t,
                          bootSessionUUID="fixture-boot")
            result = self.policy.update(sample, t, t, t, "fixture-boot")
        self.now = end
        return result

    def ready(self):
        self.assertEqual(self.observe(90)["level"], "Full")

    def test_levels_and_worker_limits(self):
        self.assertEqual(self.observe()["level"], "Stop")
        self.assertEqual(self.observe(30)["level"], "Reduced")
        normal = self.observe(30)
        self.assertEqual((normal["level"], normal["cpuWorkers"], normal["heavySlots"]), ("Normal", 4, 1))
        full = self.observe(30)
        self.assertEqual((full["level"], full["cpuWorkers"], full["heavySlots"]), ("Full", 4, 2))
        self.sample["memory"]["pressure"] = "warning"
        reduced = self.observe()
        self.assertEqual((reduced["level"], reduced["cpuWorkers"], reduced["heavySlots"]), ("Reduced", 2, 1))
        self.assertTrue(reduced["smallOnly"])
        self.assertTrue(reduced["workersAllowed"])
        self.assertEqual(reduced["reason"], "memory warning: small jobs only")
        self.assertEqual(self.sample["memory"]["freePercent"], 80)

    def test_full_disabled_and_battery_normal(self):
        self.policy.config["fullLevelEnabled"] = False
        self.assertEqual(self.observe(120)["level"], "Normal")
        self.sample["power"].update(source="battery", adapterWatts=None, isCharging=False)
        result = self.observe(120)
        self.assertEqual((result["level"], result["cpuWorkers"], result["heavySlots"]), ("Normal", 2, 1))
        self.sample["power"]["batteryPercent"] = 30
        self.assertEqual(self.observe()["level"], "Normal")
        self.sample["power"]["batteryPercent"] = 29
        self.assertEqual(self.observe()["level"], "Stop")
        self.sample["memory"]["pressure"] = "warning"
        self.assertEqual(self.observe()["level"], "Stop")
        self.sample["power"]["batteryPercent"] = 15
        self.assertFalse(self.observe()["cancel"])
        self.sample["power"]["batteryPercent"] = 14
        self.assertTrue(self.observe()["cancel"])

    def test_invalid_unavailable_and_stop_recovery_block_workers(self):
        self.ready()
        for invalid in (None, False, 0, "", {}, [1], ["power", None]):
            with self.subTest(invalid=invalid):
                result = self.observe(unavailable=invalid)
                self.assertEqual(result["level"], "Stop")
                self.assertFalse(result["workersAllowed"])
        self.sample["memory"]["pressure"] = "critical"
        self.assertEqual(self.observe(unavailable=[])["level"], "Stop and cancel")
        self.sample["memory"]["pressure"] = "normal"
        self.assertFalse(self.observe(58)["workersAllowed"])
        self.assertFalse(self.observe(2)["workersAllowed"])
        self.assertTrue(self.observe(60)["workersAllowed"])

    def test_heat_dwell_is_240_seconds_per_rung(self):
        self.ready()
        self.assertEqual(self.observe(thermalState="serious")["level"], "Stop")
        start = self.observe(thermalState="fair")
        self.assertEqual(start["nextStepUp"], self.now + 240)
        self.assertEqual(self.observe(238)["level"], "Stop")
        self.assertEqual(self.observe(2)["level"], "Reduced")
        self.assertEqual(self.observe(238)["level"], "Reduced")
        self.assertEqual(self.observe(2)["level"], "Normal")
        self.assertEqual(self.observe(240)["level"], "Normal")
        self.assertEqual(self.observe(240, thermalState="nominal")["level"], "Full")

    def test_continuity_during_safety_stops(self):
        for hazard in ("heat", "memory", "battery", "lid"):
            with self.subTest(hazard=hazard):
                self.setUp()
                self.ready()
                self.sample["memory"]["swapUsedBytes"] = 500 * 1024 * 1024
                if hazard == "heat":
                    self.sample["thermalState"] = "serious"
                elif hazard == "memory":
                    self.sample["memory"]["pressure"] = "critical"
                elif hazard == "battery":
                    self.sample["power"]["batteryPercent"] = 14
                else:
                    self.sample["power"].update(source="battery", adapterWatts=None)
                    self.sample["lidClosed"] = True
                self.observe(120)
                self.sample["instanceUUID"] = "new-monitor"
                self.observe(2)
                self.sample["thermalState"] = "nominal"
                self.sample["memory"].update(pressure="normal", swapUsedBytes=0)
                self.sample["power"]["batteryPercent"] = 80
                self.sample["lidClosed"] = False
                recovered = self.observe(2)
                # The first healthy observation occurs two seconds before self.now.
                self.assertEqual(recovered["nextStepUp"], self.now - 2 + (240 if hazard == "heat" else 60 if hazard == "memory" else 30))
                self.assertEqual(self.observe(240 if hazard == "heat" else 60 if hazard == "memory" else 30)["level"], "Reduced" if hazard == "heat" else "Stop")

    def test_memory_dwell_60_and_missing_dwell_30(self):
        self.ready()
        self.sample["memory"]["pressure"] = "warning"
        self.assertEqual(self.observe()["level"], "Reduced")
        self.sample["memory"]["pressure"] = "normal"
        self.assertEqual(self.observe(58)["level"], "Reduced")
        self.assertEqual(self.observe(2)["level"], "Normal")
        self.assertEqual(self.observe(60)["level"], "Full")
        self.assertEqual(self.observe(unavailable=["lid"])["level"], "Stop")
        self.assertEqual(self.observe(28, unavailable=[])["level"], "Stop")
        self.assertEqual(self.observe(2)["level"], "Reduced")

    def test_memory_blip_does_not_shorten_heat_dwell(self):
        self.ready()
        self.observe(thermalState="serious")
        self.sample["memory"]["pressure"] = "warning"
        self.assertEqual(self.observe(60, thermalState="fair")["level"], "Stop")
        self.sample["memory"]["pressure"] = "normal"
        self.assertEqual(self.observe(178)["level"], "Stop")
        self.assertEqual(self.observe(2)["level"], "Reduced")

    def test_warning_during_missing_reading_recovery_gets_memory_dwell(self):
        self.ready()
        self.observe(unavailable=["memory"])
        self.observe(20, unavailable=[])
        self.sample["memory"]["pressure"] = "warning"
        warning = self.observe()
        self.assertEqual(warning["nextStepUp"], self.now + 60)
        self.assertEqual(self.observe(58)["level"], "Stop")
        self.assertEqual(self.observe(2)["level"], "Reduced")

    def test_wattage_change_never_resets_recovery_or_ready(self):
        self.ready()
        self.sample["power"]["adapterWatts"] = 60
        self.assertEqual(self.observe()["level"], "Full")
        self.observe(thermalState="serious")
        self.observe(120, thermalState="nominal")
        self.sample["power"]["adapterWatts"] = 94
        self.assertEqual(self.observe(120)["level"], "Reduced")

    def test_secondary_thermal_warning_and_combined_causes_keep_heat_dwell(self):
        self.ready()
        self.assertEqual(self.observe(thermalWarning=True)["level"], "Stop")
        self.assertEqual(self.observe(238, thermalWarning=False)["level"], "Stop")
        self.assertEqual(self.observe(2)["level"], "Reduced")
        for memory, battery, lid in (("critical", 80, False), ("normal", 14, False), ("normal", 80, True)):
            self.policy = resource.AdmissionPolicy({"maxHeavyJobs": 2})
            self.sample["memory"]["pressure"] = memory
            self.sample["power"].update(source="battery", adapterWatts=None, batteryPercent=battery)
            self.sample["lidClosed"] = lid
            result = self.observe(thermalState="serious")
            self.assertTrue(result["cancel"])
            self.assertEqual(result["dwellSeconds"], 240)

    def test_strict_cancellation_precedence_and_lid(self):
        for change in ({"thermalState": "critical"},
                       {"memory": {"pressure": "critical"}},
                       {"thermalEmergencySleep": True}):
            with self.subTest(change=change):
                self.policy = resource.AdmissionPolicy({"maxHeavyJobs": 2})
                sample = dict(copy.deepcopy(self.sample), unavailable=["power"], **change)
                self.assertTrue(self.policy.update(sample, 0, 0, 0, "fixture")["cancel"])
        self.policy = resource.AdmissionPolicy({"maxHeavyJobs": 2})
        self.sample["lidClosed"] = True
        self.assertEqual(self.observe(120)["level"], "Full")
        self.sample["power"]["source"] = "battery"
        self.assertEqual(self.observe()["level"], "Stop and cancel")

    def test_october_22_incident_is_mocked_not_historical_replay(self):
        # No historical reading for the crash day is available. This is only a
        # synthetic serious/critical heat and memory safety boundary regression.
        self.ready()
        self.assertEqual(self.observe(thermalState="serious")["level"], "Stop")
        self.assertTrue(self.observe(thermalState="critical")["cancel"])
        self.assertTrue(self.observe(600, thermalState="nominal")["cancel"])

    def test_missing_invalid_and_stale_readings_stop_new_work(self):
        for change in ({"timestamp": 0}, {"uptimeSeconds": 0}, {"bootSessionUUID": "old"},
                       {"thermalState": "unknown"}, {"lidClosed": None},
                       {"memory": {"pressure": "normal", "swapUsedBytes": float("nan")}},
                       {"power": {"source": "ac", "batteryPercent": 80, "isCharging": True,
                                  "adapterWatts": float("inf")}}):
            with self.subTest(change=change):
                self.ready()
                sample = dict(self.sample, timestamp=self.now, uptimeSeconds=self.now,
                              bootSessionUUID="fixture-boot", sequence=self.now)
                sample.update(change)
                result = self.policy.update(sample, self.now, self.now, self.now, "fixture-boot")
                self.assertEqual(result["heavySlots"], 0)
                self.assertFalse(result["workersAllowed"])
        self.assertEqual(self.policy.update(None, self.now, self.now, self.now, "fixture-boot")["level"], "Stop")

    def test_swap_growth_rejects_warning_and_sustained_growth(self):
        self.ready()
        self.sample["memory"].update(pressure="warning", swapUsedBytes=1024)
        self.assertEqual(self.observe()["level"], "Stop")
        self.sample["memory"]["pressure"] = "normal"
        self.observe(120)
        self.sample["memory"]["swapUsedBytes"] = 300 * 1024 * 1024
        self.observe()
        self.assertEqual(self.observe(4)["level"], "Stop")

    def test_caps_follow_owner_and_playwright_stays_one(self):
        for workers in (1, 2, 4):
            for command in (["vitest", "run"], ["node", "--test"], ["playwright", "test"]):
                argv, env = resource.caps(command, "test", False, "/unused", {}, workers)
                self.assertEqual(env["FM_RESOURCE_CPU_WORKERS"], str(workers))
                self.assertEqual(env["FM_RESOURCE_BROWSER_WORKERS"], "1")
                if command[0] == "playwright":
                    self.assertIn("--workers=1", argv)
                elif command[0] == "node":
                    self.assertIn(f"--test-concurrency={workers}", argv)
                else:
                    self.assertIn(f"--maxWorkers={workers}", argv)


class LevelOwnerTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="fm-level-", dir="/tmp")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        self.config = dict(schemaVersion=1, stateDirectory=str(self.root / "state"),
                           socketPath=str(self.root / "socket"), monitorPath=str(self.root / "sample"),
                           policyMode="on", fullLevelEnabled=True, maxHeavyJobs=2,
                           maxResidentWorkers=12, memoryMiB=10240, recoverySeconds=120, graceSeconds=1)
        self.now = 1000
        self.rows = {100: {"start": "fixture-start", "ppid": 99, "pgid": 100, "rssKiB": 0}}
        for name, value in (("process_table", lambda pids=None: {pid: row for pid, row in self.rows.items()
                            if pids is None or pid in pids}), ("boot_id", lambda: "fixture-boot"),
                            ("host_capacity", lambda: {"memoryMiB": 32768, "cores": 15, "load1": 0}),
                            ("uptime", lambda: self.now), ("time.time", lambda: self.now),
                            ("time.monotonic", lambda: self.now)):
            patcher = mock.patch.object(resource, name, value) if "." not in name else mock.patch.object(resource.time, name.split(".")[1], value)
            patcher.start()
            self.addCleanup(patcher.stop)
        self.sample = copy.deepcopy(SAMPLE)
        self.sample["power"].update(source="ac", adapterWatts=94, isCharging=True)
        self.budget = resource.Budget(self.config, resource.config_digest(self.config))
        self.addCleanup(self.budget.lock.close)
        self.step(90)

    def step(self, seconds=0):
        for _ in range(seconds // 2 + 1):
            self.now += 2
            self.sample.update(timestamp=self.now, uptimeSeconds=self.now,
                               sequence=self.now, bootSessionUUID="fixture-boot")
            (self.root / "sample").write_text(json.dumps(self.sample))
            self.budget.tick()

    def request(self, op, **values):
        return self.budget.handle(dict(op=op, configDigest=self.budget.digest, **values))

    def acquire(self, kind, **values):
        token = uuid.uuid4().hex
        result = self.request("acquire", token=token, controller={"boot": "fixture-boot", "pid": 100,
                              "start": "fixture-start"}, parent=99, **{"class": kind, "task": "fixture", **values})
        return token, result["state"]

    def test_builds_overlap_and_manual_emergency_cap_holds(self):
        self.assertEqual(self.acquire("build")[1], "leased")
        self.assertEqual(self.acquire("exclusive")[1], "queued")
        self.step(30)
        self.assertEqual(self.acquire("build")[1], "leased")
        self.assertEqual(self.acquire("graph")[1], "queued")
        self.assertEqual(self.request("status")["availableHeavySlots"], 0)

    def test_headroom_has_no_count_ceiling_and_staggers_each_start(self):
        self.config.pop("maxHeavyJobs")
        self.budget.host["cores"] = 64
        self.step()
        tokens = []
        with mock.patch.object(resource, "host_capacity", return_value={"memoryMiB": 32768, "cores": 64, "load1": 0}):
            for _ in range(6):
                token, state = self.acquire("graph")
                self.assertEqual(state, "leased")
                tokens.append(token)
                queued, state = self.acquire("graph")
                self.assertEqual(state, "queued")
                self.request("cancel-queued", token=queued)
                self.step(30)
        self.assertEqual(len(self.request("status")["leases"]), 6)
        self.assertIsNone(self.request("status")["availableHeavySlots"])

    def test_memory_floor_reserves_unresident_jobs_and_rejects_unknown_free(self):
        self.config.pop("maxHeavyJobs")
        self.sample["memory"]["freePercent"] = 34
        self.step()
        self.assertEqual(self.acquire("test")[1], "leased")
        self.step(30)
        self.assertEqual(self.acquire("test")[1], "queued")
        for value in (None, float("nan"), -1, 101):
            self.sample["memory"]["freePercent"] = value
            self.step()
            self.assertEqual(len(self.request("status")["leases"]), 1)

    def test_malformed_memory_holds_resident_and_compute_admission(self):
        for memory in (None, [], "unknown"):
            with self.subTest(memory=memory):
                self.sample["memory"] = memory
                self.step()
                self.assertEqual(self.acquire("worker")[1], "queued")
                self.assertEqual(self.acquire("test")[1], "queued")
                self.assertEqual(self.request("status")["policy"]["level"], "Stop")
                self.assertFalse(self.budget.data["leases"])

    def nested(self, token, kind, memory):
        return self.request("inherit", token=token,
                            controller={"boot": "fixture-boot", "pid": 100, "start": "fixture-start"},
                            **{"class": kind, "memoryMiB": memory})

    def bind_nested(self, token, rss):
        self.rows[100]["rssKiB"] = rss * 1024
        lease = self.budget.data["leases"][token]
        lease["group"] = {"pid": 100, "boot": "fixture-boot", "start": "fixture-start"}
        lease["members"] = [lease["group"]]

    def test_nested_reservations_enforce_individual_limit(self):
        token, state = self.acquire("test")
        self.assertEqual(state, "leased")
        self.bind_nested(token, 0)
        with self.assertRaises(resource.Refusal):
            self.acquire("test", memoryMiB=12288)
        with self.assertRaisesRegex(resource.Refusal, "invalid nested reservation: 12288 MiB is outside "
                                    "the allowed test range of 1024-10240 MiB"):
            self.nested(token, "test", 12288)
        self.assertEqual(self.budget.data["leases"][token]["memoryMiB"], 1024)
        self.assertTrue(self.nested(token, "test", 10240)["ok"])
        self.assertEqual(self.budget.data["leases"][token]["memoryMiB"], 10240)

    def test_refreshed_automatic_reservation_cannot_exceed_individual_limit(self):
        token, state = self.acquire("test")
        self.assertEqual(state, "leased")
        queued, state = self.acquire("test")
        self.assertEqual(state, "queued")
        self.bind_nested(token, 9216)
        self.step(32)
        status = self.request("status")
        self.assertEqual(status["policy"]["level"], "Full")
        self.assertEqual(status["taskReservationsMiB"]["test"]["fixture"], 11520)
        self.assertEqual(status["reservationsMiB"]["test"], 1024)
        self.assertNotIn(queued, status["leases"])
        self.assertIn(queued, [q["token"] for q in status["queue"]])
        with self.assertRaisesRegex(resource.Refusal, "invalid nested reservation: task fixture's measured test "
                                    "minimum of 11520 MiB exceeds the individual reservation limit of 10240 MiB"):
            self.nested(token, "test", None)
        self.assertEqual(self.acquire("graph")[1], "leased")

    def test_adaptive_aggregate_can_exceed_individual_limit(self):
        self.assertEqual(self.acquire("test", memoryMiB=6144)[1], "leased")
        self.step(30)
        self.assertEqual(self.acquire("test", memoryMiB=6144)[1], "leased")
        self.assertEqual(sum(l["memoryMiB"] for l in self.request("status")["leases"].values()), 12288)

    def test_nested_growth_charges_only_unresident_memory(self):
        token, state = self.acquire("build")
        self.assertEqual(state, "leased")
        self.bind_nested(token, 3072)
        self.sample["memory"]["freePercent"] = 40
        self.step()
        self.assertTrue(self.nested(token, "build", 4096)["ok"])
        self.assertEqual(self.budget.data["leases"][token]["memoryMiB"], 4096)

    def test_nested_growth_renews_pending_memory_across_recovery(self):
        token, state = self.acquire("test")
        self.assertEqual(state, "leased")
        self.bind_nested(token, 128)
        self.step(62)
        self.sample["memory"]["freePercent"] = 42
        self.step()
        self.assertTrue(self.nested(token, "test", 3072)["ok"])
        increased = self.now
        self.assertEqual(self.request("status")["policy"]["level"], "Full")
        self.assertEqual(self.acquire("browser")[1], "queued")
        self.budget.lock.close()
        self.budget = resource.Budget(self.config, resource.config_digest(self.config))
        self.addCleanup(self.budget.lock.close)
        self.assertEqual(self.budget.data["leases"][token]["reservationUpdated"], increased)
        self.step(92)
        self.assertTrue(any(l["class"] == "browser" for l in self.budget.data["leases"].values()))

    def fill_heavy_slots(self):
        tokens = []
        for _ in range(2):
            token, state = self.acquire("build")
            self.assertEqual(state, "leased")
            tokens.append(token)
            self.step(30)
        return tokens

    def test_priority_request_is_admitted_ahead_of_earlier_request(self):
        first, second = self.fill_heavy_slots()
        plain, state = self.acquire("test")
        self.assertEqual(state, "queued")
        check, state = self.acquire("test", priority=True)
        self.assertEqual(state, "queued")
        running = copy.deepcopy(self.budget.data["leases"][second])
        self.request("release", token=first)
        self.step(30)
        leases = self.request("status")["leases"]
        self.assertIn(check, leases)
        self.assertTrue(leases[check]["priority"])
        self.assertNotIn(plain, leases)
        self.assertEqual(self.budget.data["leases"][second], running)

    def test_waiting_priority_request_holds_heavy_start_but_not_running_leases(self):
        self.config["maxHeavyJobs"] = 3
        self.step()
        tokens = self.fill_heavy_slots()
        exclusive, state = self.acquire("exclusive", priority=True)
        self.assertEqual(state, "queued")
        plain, state = self.acquire("test")
        self.assertEqual(state, "queued")
        self.step(30)
        self.assertNotIn(plain, self.request("status")["leases"])
        self.assertEqual(sorted(self.budget.data["leases"]), sorted(tokens))
        # Fixture leases share one controller, so the held request reports at once.
        self.assertIn(f"queued priority request={exclusive}", json.dumps(self.budget.data["events"]))
        for token in tokens:
            self.request("release", token=token)
        self.step(30)
        self.assertEqual(list(self.request("status")["leases"]), [exclusive])

    def test_worker_waits_when_it_would_take_priority_memory(self):
        self.fill_heavy_slots()
        self.step(62)  # Running reservations are resident; only free memory counts.
        check, state = self.acquire("test", priority=True)
        self.assertEqual(state, "queued")
        # 1024 MiB of 32768 leaves 30.875% free; another 512 MiB would not.
        self.sample["memory"]["freePercent"] = 34
        self.step()
        worker, state = self.acquire("worker")
        self.assertEqual(state, "queued")
        self.request("cancel-queued", token=check)
        self.step()
        self.assertIn(worker, self.request("status")["leases"])

    def test_worker_is_admitted_when_priority_memory_still_fits(self):
        self.fill_heavy_slots()
        check, state = self.acquire("test", priority=True)
        self.assertEqual(state, "queued")
        worker, state = self.acquire("worker")
        self.assertEqual(state, "leased")
        self.assertIn(check, [q["token"] for q in self.request("status")["queue"]])

    def test_oversize_priority_request_does_not_block_others(self):
        token, state = self.acquire("test")
        self.assertEqual(state, "leased")
        check, state = self.acquire("test", priority=True)
        self.assertEqual(state, "queued")
        self.bind_nested(token, 9216)
        self.step(32)
        status = self.request("status")
        self.assertEqual(status["taskReservationsMiB"]["test"]["fixture"], 11520)
        self.assertIn(check, [q["token"] for q in status["queue"]])
        self.assertEqual(self.acquire("graph")[1], "leased")
        self.assertEqual(self.acquire("worker")[1], "leased")

    def test_priority_class_outside_level_does_not_block_others(self):
        self.sample["memory"]["pressure"] = "warning"
        self.step(30)
        self.assertTrue(self.budget.decision["smallOnly"])
        build, state = self.acquire("build", priority=True)
        self.assertEqual(state, "queued")
        self.assertEqual(self.acquire("test")[1], "leased")
        self.assertIn(build, [q["token"] for q in self.request("status")["queue"]])

    def test_priority_is_refused_for_worker_leases(self):
        with self.assertRaisesRegex(resource.Refusal, "priority applies only to compute classes"):
            self.acquire("worker", priority=True)
        with self.assertRaisesRegex(resource.Refusal, "priority applies only to compute classes"):
            self.acquire("test", priority="yes")

    def test_exclusive_jobs_exclude_all_other_heavy_classes(self):
        for kind in ("test", "graph", "browser", "build", "exclusive"):
            with self.subTest(kind=kind):
                token, state = self.acquire("exclusive")
                self.assertEqual(state, "leased")
                self.step(30)
                queued, state = self.acquire(kind)
                self.assertEqual(state, "queued")
                self.request("cancel-queued", token=queued)
                self.request("release", token=token)
                token, state = self.acquire(kind)
                self.assertEqual(state, "leased")
                self.step(30)
                queued, state = self.acquire("exclusive")
                self.assertEqual(state, "queued")
                self.request("cancel-queued", token=queued)
                self.request("release", token=token)

    def test_nested_builds_can_overlap_other_builds(self):
        self.acquire("build")
        self.step(30)
        token, state = self.acquire("test")
        self.assertEqual(state, "leased")
        self.bind_nested(token, 0)
        self.assertTrue(self.nested(token, "build", 3072)["ok"])
        self.assertEqual(self.budget.data["leases"][token]["class"], "build")

    def test_cpu_headroom_and_idle_lease_alarm(self):
        self.config.pop("maxHeavyJobs")
        self.step()
        running, _ = self.acquire("graph")
        self.step(30)
        self.budget.host["load1"] = 10  # Four more workers beside it would exceed 15 - 2.
        token, state = self.acquire("test")
        self.assertEqual(state, "queued")
        self.step(30)
        self.assertIn(token, self.budget.data["leases"])
        self.request("release", token=running)
        self.rows[101] = {"start": "idle-child", "ppid": 100, "pgid": 101,
                          "rssKiB": 1000, "cpuSeconds": 0.01}
        self.request("bind", token=token, group={"boot": "fixture-boot", "pid": 101, "start": "idle-child"})
        self.step(604)
        self.assertTrue(self.budget.data["leases"][token]["idleCPU"])
        self.budget.host.update(cores=6, load1=0)
        self.assertEqual(self.acquire("graph")[1], "leased")
        self.step(30)
        events = (self.root / "state/transitions.jsonl").read_text().splitlines()
        self.assertEqual(sum("host-budget-possibly-hung" in event for event in events), 1)
        self.rows[101]["cpuSeconds"] += 2
        self.step()
        self.assertFalse(self.budget.data["leases"][token]["idleCPU"])

    def test_empty_heavy_slot_admits_waiting_job_whatever_load_reads(self):
        # Resident agent CLIs raise load1 far beyond the cores they use: 26 of
        # them read 17 on 15 cores. Load alone never leaves the heavy slot
        # empty while work waits; memory still gates that job, and load still
        # gates a second concurrent one.
        self.config["maxResidentWorkers"] = 26
        for _ in range(26):
            self.assertEqual(self.acquire("worker")[1], "leased")
        def heavy():
            return [token for token, lease in self.budget.data["leases"].items() if lease["class"] != "worker"]
        busy = {"memoryMiB": 32768, "cores": 15, "load1": 17}
        with mock.patch.object(resource, "host_capacity", return_value=busy):
            self.sample["memory"]["freePercent"] = 33  # 1 GiB more would leave under 30% free.
            self.step(62)  # Worker reservations stop counting as pending memory.
            first, state = self.acquire("test")
            self.assertEqual(state, "queued")
            self.sample["memory"]["freePercent"] = 80
            self.step()
            self.assertEqual(heavy(), [first])
            self.step(30)
            second, state = self.acquire("test")
            self.assertEqual(state, "queued")
            self.step(30)
            self.assertEqual(heavy(), [first])
            self.assertEqual(self.request("status")["availableHeavySlots"], 1)
            self.request("release", token=first)
            self.step()
            self.assertEqual(heavy(), [second])

    def test_external_heavy_job_keeps_load_gate_for_managed_work(self):
        # An observed external CI job is real heavy work, so load still gates
        # a managed job beside it; once it exits, the empty slot admits it.
        self.config["externalHeavyProcesses"] = ["Runner.Worker"]
        busy = {"memoryMiB": 32768, "cores": 15, "load1": 17}
        with mock.patch.object(resource, "host_capacity", return_value=busy), \
                mock.patch.object(resource, "external_heavy_processes",
                                  return_value={4242: {"name": "Runner.Worker", "start": "fixture"}}) as observed:
            self.step()
            token, state = self.acquire("test")
            self.assertEqual(state, "queued")
            self.assertEqual(self.request("status")["availableHeavySlots"], 1)
            observed.return_value = {}
            self.step()
            self.assertIn(token, self.budget.data["leases"])

    def test_battery_and_fair_heat_retain_live_leases_but_hold_additional_work(self):
        self.config.pop("maxHeavyJobs")
        self.step()
        first, _ = self.acquire("test")
        self.step(30)
        second, _ = self.acquire("graph")
        self.sample["thermalState"] = "fair"
        self.step(30)
        token, state = self.acquire("graph")
        self.assertEqual(state, "queued")
        self.assertEqual(set(self.budget.data["leases"]), {first, second})
        self.assertFalse(any("cancelAt" in l for l in self.budget.data["leases"].values()))
        self.sample["power"].update(source="battery", adapterWatts=None, isCharging=False)
        self.step(92)
        self.assertEqual(self.budget.heavy_slots(), 1)
        self.assertIn(token, [q["token"] for q in self.budget.data["queue"]])

    def test_request_reuses_tick_and_saves_ledger_once(self):
        with mock.patch.object(resource, "process_table", wraps=resource.process_table) as processes, \
                mock.patch.object(resource, "atomic_json", wraps=resource.atomic_json) as writes:
            self.acquire("test")
        self.assertEqual(processes.call_args_list, [mock.call([100])])
        self.assertEqual([call.args[0] for call in writes.call_args_list], [self.budget.path])

    def test_pending_policy_activates_with_resident_lease_and_recovers_partial_write(self):
        token, _ = self.acquire("worker", restartProtocol=1)
        path = self.root / "config.json"
        path.write_text(json.dumps(self.config))
        self.budget.data["pendingPolicy"] = str(path)
        self.step()
        desired = json.loads(path.read_text())
        self.assertEqual(desired["policyMode"], "on")
        self.assertNotIn("maxHeavyJobs", desired)
        self.assertIn(token, self.budget.data["leases"])
        self.budget.data["pendingConfigWrite"] = str(path)
        self.budget.save()
        self.budget.lock.close()
        replacement = resource.Budget(desired, resource.config_digest(desired))
        self.addCleanup(replacement.lock.close)
        self.assertIn(token, replacement.data["leases"])
        self.assertNotIn("pendingConfigWrite", replacement.data)

    def test_offline_install_preserves_emergency_evidence_and_refuses_nonempty_ledger(self):
        path = self.root / "config.json"
        path.write_text(json.dumps(self.config))
        token, _ = self.acquire("worker")
        self.budget.lock.close()
        args = types.SimpleNamespace(destination=str(self.root / "installed"), wait=False)
        self.assertEqual(resource.install_owner(args, str(path), self.config, self.budget.digest), 75)
        self.assertFalse((self.root / "installed/fm_resource.py").exists())
        self.request("release", token=token)
        self.request("emergency", evidence="Synthetic retained emergency")
        emergency = self.budget.data["emergency"]
        self.assertEqual(resource.install_owner(args, str(path), self.config, self.budget.digest), 0)
        installed = json.loads((self.root / "state/ledger.json").read_text())
        self.assertEqual(installed["emergency"], emergency)
        self.assertEqual(json.loads(path.read_text())["policyMode"], "on")
        self.assertTrue((self.root / "installed/fm-resource-run").exists())

    def test_policy_log_capacity_and_write_failure_do_not_stop_safety(self):
        path = self.root / "state/policy.jsonl"
        archive = self.root / "state/policy.jsonl.1"
        with mock.patch.object(resource, "POLICY_LOG_LIMIT", path.stat().st_size + 1):
            self.step()
            self.assertTrue(archive.exists())
        with mock.patch.object(resource, "POLICY_LOG_LIMIT", path.stat().st_size + 1):
            self.sample["memory"]["pressure"] = "critical"
            with mock.patch("sys.stderr"):
                self.step()
            self.assertIn("capacity exhausted", self.request("status")["policyLogError"])
            self.assertEqual(self.budget.decision["level"], "Stop and cancel")
        self.budget.lock.close()
        self.budget = resource.Budget(self.config, resource.config_digest(self.config))
        self.addCleanup(self.budget.lock.close)
        self.assertIn("capacity exhausted", self.request("status")["policyLogError"])
        self.step()
        record = json.loads(path.read_text().splitlines()[-1])
        self.assertIn("capacity exhausted", record["previousLoggingError"])
        self.assertIsNone(self.request("status")["policyLogError"])

    def test_warning_allows_one_small_and_resident_sessions(self):
        self.sample["memory"]["pressure"] = "warning"
        self.step()
        self.assertEqual(self.acquire("build")[1], "queued")
        self.assertEqual(self.acquire("worker")[1], "leased")
        token, state = self.acquire("browser")
        self.assertEqual(state, "leased")
        self.assertEqual(self.budget.data["leases"][token]["cpuWorkers"], 2)
        self.assertEqual(self.acquire("test")[1], "queued")

    def test_resident_waits_for_stop_recovery(self):
        self.sample["memory"]["pressure"] = "critical"
        self.step()
        self.sample["memory"]["pressure"] = "normal"
        self.step()
        token, state = self.acquire("worker")
        self.assertEqual(state, "queued")
        self.step(58)
        self.assertNotIn(token, self.budget.data["leases"])
        self.step(60)
        self.assertIn(token, self.budget.data["leases"])

    def test_shadow_preserves_legacy_slot_memory_lid_and_worker_caps(self):
        self.config["policyMode"] = "shadow"
        self.step(122)
        self.assertEqual(self.budget.reason, "ready")
        self.assertEqual(self.budget.decision["level"], "Full")
        token, state = self.acquire("test")
        self.assertEqual(state, "leased")
        self.assertEqual(self.budget.data["leases"][token]["cpuWorkers"], 2)
        self.assertEqual(self.acquire("graph")[1], "queued")
        self.request("release", token=token)
        self.sample["memory"]["pressure"] = "warning"
        self.step()
        self.assertEqual(self.budget.reason, resource.MEMORY_WARNING)
        self.assertEqual(self.budget.heavy_slots(), 0)
        self.assertEqual(self.acquire("worker")[1], "leased")
        self.sample["lidClosed"] = True
        self.step()
        self.assertEqual(self.budget.reason, resource.MEMORY_WARNING)
        self.assertEqual(self.budget.decision["level"], "Reduced")
        record = json.loads((self.root / "state/policy.jsonl").read_text().splitlines()[-1])
        self.assertEqual(record["mode"], "shadow")
        self.assertEqual(record["decision"], self.budget.reason)
        self.assertEqual(record["clock"], {"wall": self.now, "monotonic": self.now,
                                           "uptime": self.now, "boot": "fixture-boot"})

    def test_shadow_reports_external_process_without_restricting_admission(self):
        self.config.update(policyMode="shadow", externalHeavyProcesses=["Runner.Worker"])
        observation = {123: {"name": "Runner.Worker", "start": "1"}}
        with mock.patch.object(resource, "external_heavy_processes", return_value=observation):
            self.step(122)
            status = self.request("status")
            self.assertEqual(status["externalHeavyProcesses"], observation)
            self.assertEqual(status["availableHeavySlots"], 1)
            token, state = self.acquire("exclusive")
            self.assertEqual(state, "leased")
            self.assertEqual(self.request("status")["availableHeavySlots"], 0)
            self.assertEqual(self.acquire("test")[1], "queued")
            self.request("release", token=token)
            self.assertEqual(self.request("status")["availableHeavySlots"], 1)

    def test_measured_peaks_and_defaults_are_exposed(self):
        self.budget.data["taskPeakMiB"] = {"exclusive": {"fixture": {"peakMiB": 1591, "observed": 0}},
                                           "browser": {"fixture": {"peakMiB": 2048, "observed": 0}}}
        status = self.request("status")
        self.assertEqual(status["reservationsMiB"], resource.CLASSES)
        self.assertEqual(status["taskReservationsMiB"], {"exclusive": {"fixture": 2048}, "browser": {"fixture": 2560}})
        token, state = self.acquire("exclusive")
        self.assertEqual(state, "leased")
        self.assertEqual(self.budget.data["leases"][token]["memoryMiB"], 2048)
        self.assertIn("earliest-step-up=", status["summary"])
        self.assertIn("since=", status["summary"])
        self.config["policyMode"] = "shadow"
        self.assertEqual(self.budget.reservation("exclusive"), 4096)

    def test_shadow_preserves_legacy_battery_lid_cancellation(self):
        self.config["policyMode"] = "shadow"
        self.step(122)
        token, state = self.acquire("test")
        self.assertEqual(state, "leased")
        self.sample["power"].update(source="battery", adapterWatts=None, isCharging=False)
        self.sample["lidClosed"] = True
        self.step()
        self.assertTrue(self.budget.decision["cancel"])
        self.assertIn("cancelAt", self.budget.data["leases"][token])

    def test_recorded_process_tree_peak_survives_release_and_restart(self):
        token, _ = self.acquire("test")
        self.rows[101] = {"start": "fixture-child", "ppid": 100, "pgid": 101, "rssKiB": 1024000}
        self.request("bind", token=token, group={"boot": "fixture-boot", "pid": 101, "start": "fixture-child"})
        self.step()
        self.assertEqual(self.budget.data["leases"][token]["peakMiB"], 1000)
        self.assertEqual(self.budget.reservation("test", "fixture"), 1280)
        self.assertEqual(self.budget.reservation("test", "another-task"), 1024)
        self.rows.pop(101)
        with mock.patch.object(resource, "group_exists", return_value=False):
            self.step()
        self.assertNotIn(token, self.budget.data["leases"])
        self.budget.lock.close()
        replacement = resource.Budget(self.config, resource.config_digest(self.config))
        self.addCleanup(replacement.lock.close)
        self.assertEqual(replacement.reservation("test", "fixture"), 1280)
        self.assertEqual(replacement.reservation("test"), 1024)

    def test_one_task_peak_does_not_raise_other_tasks_reservations(self):
        # One large test run used to set every test job's floor. Each task
        # now pays only for its own history.
        big, state = self.acquire("test", task="big-suite")
        self.assertEqual(state, "leased")
        self.bind_nested(big, 6156)
        self.step()
        self.assertEqual(self.budget.reservation("test", "big-suite"), 7744)
        self.assertEqual(self.budget.reservation("test", "small-suite"), 1024)
        self.step(30)
        small, state = self.acquire("test", task="small-suite")
        self.assertEqual(state, "leased")
        self.assertEqual(self.budget.data["leases"][small]["memoryMiB"], 1024)
        # The fixture's emergency cap of two heavy leases is now full, so an
        # accepted explicit request queues with the reservation it asked for.
        explicit, state = self.acquire("test", task="small-suite", memoryMiB=2048)
        self.assertEqual(state, "queued")
        self.assertIn((explicit, 2048), [(q["token"], q["memoryMiB"]) for q in self.budget.data["queue"]])
        with self.assertRaisesRegex(resource.Refusal, "invalid or oversized reservation: 4096 MiB is outside the "
                                    "allowed test range of 7744-10240 MiB for task big-suite"):
            self.acquire("test", task="big-suite", memoryMiB=4096)
        self.assertEqual(self.acquire("test", task="big-suite", memoryMiB=7744)[1], "queued")

    def test_class_wide_peaks_are_dropped_and_queued_jobs_admit_at_task_default(self):
        self.budget.data["classPeakMiB"] = {"test": 6156}
        self.budget.data["queue"].append({"token": uuid.uuid4().hex,
            "controller": {"boot": "fixture-boot", "pid": 100, "start": "fixture-start"}, "parent": 99,
            "class": "test", "memoryMiB": 7744, "automaticReservation": True, "priority": False,
            "restartProtocol": 1, "task": "queued-task", "queued": self.now})
        self.budget.save()
        self.budget.lock.close()
        self.budget = resource.Budget(self.config, resource.config_digest(self.config))
        self.addCleanup(self.budget.lock.close)
        self.assertNotIn("classPeakMiB", self.budget.data)
        self.assertEqual(self.budget.reservation("test", "queued-task"), 1024)
        self.step(92)
        leases = list(self.budget.data["leases"].values())
        self.assertEqual([(l["task"], l["memoryMiB"]) for l in leases], [("queued-task", 1024)])
        self.assertNotIn("classPeakMiB", json.loads((self.root / "state/ledger.json").read_text()))

    def test_learned_task_peaks_are_bounded(self):
        for n in range(resource.TASK_PEAK_LIMIT + 3):
            self.budget.learn_peak("test", f"task-{n}", 100 + n, observed=n)
        tasks = self.budget.data["taskPeakMiB"]["test"]
        self.assertEqual(len(tasks), resource.TASK_PEAK_LIMIT)
        self.assertNotIn("task-0", tasks)
        self.assertIn(f"task-{resource.TASK_PEAK_LIMIT + 2}", tasks)
        for kind, task, peak in (("worker", "t", 100), ("test", None, 100), ("test", "t", 0), ("nope", "t", 1)):
            self.budget.learn_peak(kind, task, peak)
        self.assertNotIn("t", tasks)

    def test_critical_cancels_only_compute_and_latch_requires_clear(self):
        token, _ = self.acquire("test")
        worker, _ = self.acquire("worker")
        self.sample["thermalState"] = "critical"
        self.step()
        self.assertIn("cancelAt", self.budget.data["leases"][token])
        self.assertNotIn("cancelAt", self.budget.data["leases"][worker])
        self.sample["thermalState"] = "nominal"
        self.step(600)
        self.assertEqual(self.budget.decision["level"], "Stop and cancel")
        self.request("clear-emergency", evidence="Inspected synthetic emergency evidence")
        self.step(238)
        self.assertEqual(self.budget.decision["level"], "Stop and cancel")
        self.step(2)
        self.assertEqual(self.budget.decision["level"], "Stop")
        self.assertIsNone(self.budget.data["levelPolicy"]["emergency"])

    def test_nested_large_upgrade_cannot_bypass_class_rule(self):
        self.acquire("build")
        self.step(30)
        token, _ = self.acquire("test")
        self.budget.data["leases"][token]["group"] = {"pid": 100, "boot": "fixture-boot", "start": "fixture-start"}
        with self.assertRaisesRegex(resource.Refusal, "nested exclusive upgrade refused, not queued"):
            self.request("inherit", token=token, controller={"boot": "fixture-boot", "pid": 100,
                         "start": "fixture-start"}, **{"class": "exclusive"})

    def assert_requeue_refusal(self, token, kind, memory, why):
        before = copy.deepcopy(self.budget.data["leases"][token])
        queue = copy.deepcopy(self.budget.data["queue"])
        with self.assertRaises(resource.Refusal) as caught:
            self.nested(token, kind, memory)
        message = str(caught.exception)
        self.assertIn(f"nested {kind} upgrade refused, not queued: {why}", message)
        self.assertIn(f"re-run that work as its own top-level `fm-resource-run run --class {kind}` job", message)
        # Refused, not parked: the lease is unchanged and nothing waits on it.
        self.assertEqual(self.budget.data["leases"][token], before)
        self.assertEqual(self.budget.data["queue"], queue)

    def test_nested_exclusive_beside_other_heavy_leases_is_refused_with_requeue_message(self):
        # A build stage asks for whole-Mac Nix work while a browser job runs.
        # The fixture's emergency cap allows two heavy leases.
        token, _ = self.acquire("build")
        self.bind_nested(token, 0)
        self.step(30)
        self.assertEqual(self.acquire("browser")[1], "leased")
        self.assert_requeue_refusal(token, "exclusive", None,
                                    "exclusive work runs alone and 1 other heavy lease is running")
        # The refused stage's lease still covers its own class.
        self.assertTrue(self.nested(token, "build", None)["ok"])

    def test_nested_upgrade_held_by_level_is_refused_with_requeue_message(self):
        token, _ = self.acquire("build")
        self.bind_nested(token, 0)
        self.sample["memory"]["pressure"] = "warning"
        self.step()
        self.assertEqual(self.budget.decision["level"], "Reduced")
        self.assert_requeue_refusal(token, "exclusive", None, "the current admission level holds new exclusive work (Reduced: ")

    def test_nested_upgrade_without_headroom_is_refused_with_requeue_message(self):
        token, _ = self.acquire("build")
        self.bind_nested(token, 3072)
        self.sample["memory"]["freePercent"] = 40
        self.step(62)
        self.assert_requeue_refusal(token, "build", 8192,
                                    "growing this lease from 3072 to 8192 MiB does not fit beside the running jobs")

    def test_explicit_reservation_below_measured_minimum_names_allowed_range(self):
        # A recorded 3,500 MiB exclusive peak sets a 4,416 MiB floor, so the
        # explicit 4,096 MiB retry is below it.
        self.budget.data["taskPeakMiB"] = {"exclusive": {"fixture": {"peakMiB": 3500, "observed": 0}}}
        self.assertEqual(self.budget.reservation("exclusive", "fixture"), 4416)
        token, _ = self.acquire("exclusive")
        self.bind_nested(token, 0)
        range_text = "4096 MiB is outside the allowed exclusive range of 4416-10240 MiB"
        with self.assertRaisesRegex(resource.Refusal, "invalid nested reservation: " + range_text):
            self.nested(token, "exclusive", 4096)
        with self.assertRaisesRegex(resource.Refusal, "invalid or oversized reservation: " + range_text):
            self.acquire("exclusive", memoryMiB=4096)
        with self.assertRaisesRegex(resource.Refusal, "'4096' is outside the allowed exclusive range"):
            self.nested(token, "exclusive", "4096")
        self.assertTrue(self.nested(token, "exclusive", 4416)["ok"])

    def test_config_validation_and_relaxation_direction(self):
        path = self.root / "config.json"
        for changes in ({"policyMode": "automatic"}, {"fullLevelEnabled": 1},
                        {"maxHeavyJobs": 0}, {"maxHeavyJobs": True}):
            path.write_text(json.dumps(dict(self.config, **changes)))
            with self.assertRaises(resource.Refusal):
                resource.load_config(str(path))
        previous = dict(self.config, fullLevelEnabled=False, maxHeavyJobs=1)
        self.assertTrue(resource.capacity_relaxation(previous, self.config))
        self.assertFalse(resource.capacity_relaxation(self.config, previous))
        self.assertFalse(resource.capacity_relaxation(dict(previous, policyMode="shadow"), self.config))
        self.assertFalse(resource.capacity_relaxation(previous, dict(self.config, graceSeconds=2)))

    def test_external_heavy_and_linux_config_validation(self):
        path = self.root / "config.json"
        for names in ("Runner.Worker", None, [1], [True], [{}], [""], ["/bin/job"],
                      ["job\n"], ["job\0"], ["job", "job"]):
            path.write_text(json.dumps(dict(self.config, externalHeavyProcesses=names)))
            with self.subTest(names=names), self.assertRaisesRegex(resource.Refusal, "externalHeavyProcesses"):
                resource.load_config(str(path))
        for source, mode, platform in (("unknown", "on", "linux"), ("linux", "shadow", "linux"),
                                       ("linux", "on", "darwin")):
            path.write_text(json.dumps(dict(self.config, telemetrySource=source, policyMode=mode)))
            with self.subTest(source=source, mode=mode, platform=platform), mock.patch.object(resource.sys, "platform", platform):
                with self.assertRaises(resource.Refusal):
                    resource.load_config(str(path))
        linux = dict(self.config, telemetrySource="linux", externalHeavyProcesses=["Runner.Worker"])
        linux.pop("monitorPath")
        path.write_text(json.dumps(linux))
        with mock.patch.object(resource.sys, "platform", "linux"):
            self.assertEqual(resource.load_config(str(path))[1]["externalHeavyProcesses"], ["Runner.Worker"])
        with mock.patch.object(resource.sys, "platform", "darwin"):
            path.write_text(json.dumps(dict(self.config, externalHeavyProcesses=["Runner.Worker"])))
            with self.assertRaisesRegex(resource.Refusal, "requires Linux"):
                resource.load_config(str(path))
        # The monitor default still requires its input path.
        linux.pop("telemetrySource")
        linux.pop("externalHeavyProcesses")
        path.write_text(json.dumps(linux))
        with self.assertRaisesRegex(resource.Refusal, "monitorPath"):
            resource.load_config(str(path))

    @unittest.skipUnless(sys.platform == "linux", "Linux /proc process observation")
    def test_external_heavy_ignores_matching_executable_basename(self):
        name = "external-job-" + uuid.uuid4().hex
        executable = self.root / name
        shutil.copy2(shutil.which("sleep"), executable)
        child = subprocess.Popen([str(executable), "60"], start_new_session=True)
        try:
            wait_for(lambda: os.readlink(f"/proc/{child.pid}/exe") == str(executable))
            self.assertNotEqual(Path(f"/proc/{child.pid}/comm").read_text().strip(), name)
            self.config["externalHeavyProcesses"] = [name]
            self.step()
            self.assertNotIn(child.pid, self.request("status")["externalHeavyProcesses"])
            self.assertEqual(self.request("status")["availableHeavySlots"], 2)
            token, state = self.acquire("exclusive")
            self.assertEqual(state, "leased")
        finally:
            child.terminate()
            child.wait(timeout=5)

    def test_linux_install_preserves_external_heavy_cap(self):
        self.config.update(telemetrySource="linux", externalHeavyProcesses=["Runner.Worker"])
        self.config.pop("monitorPath")
        path = self.root / "config.json"
        path.write_text(json.dumps(self.config))
        self.budget.digest = resource.config_digest(self.config)
        self.budget.data["pendingPolicy"] = str(path)
        with mock.patch.object(resource.sys, "platform", "linux"):
            self.budget.activate_pending_policy()
        self.assertEqual(json.loads(path.read_text())["maxHeavyJobs"], 2)
        self.budget.lock.close()
        destination = self.root / "installed"
        args = types.SimpleNamespace(destination=str(destination), wait=False)
        self.assertEqual(resource.install_owner(args, str(path), self.config, self.budget.digest), 0)
        self.assertEqual(json.loads(path.read_text())["maxHeavyJobs"], 2)
        self.assertEqual(json.loads(path.read_text())["externalHeavyProcesses"], ["Runner.Worker"])

    def test_empty_policy_change_preserves_latch_and_rejects_live_change(self):
        token, _ = self.acquire("test")
        self.budget.save()
        self.budget.lock.close()
        changed = dict(self.config, policyMode="shadow", fullLevelEnabled=False)
        with self.assertRaisesRegex(resource.Refusal, "policy changed"):
            resource.Budget(changed, resource.config_digest(changed))
        self.budget.data["leases"].pop(token)
        self.budget.data["emergency"] = {"timestamp": self.now, "cause": "synthetic emergency"}
        self.budget.save()
        replacement = resource.Budget(changed, resource.config_digest(changed))
        self.addCleanup(replacement.lock.close)
        self.assertEqual(replacement.data["emergency"], self.budget.data["emergency"])
        self.assertEqual(replacement.data["compatibleConfigDigests"], [])
        self.assertEqual(replacement.data["configDigest"], resource.config_digest(changed))

    def test_full_enable_relaxation_carries_live_lease(self):
        token, _ = self.acquire("worker")
        self.config["fullLevelEnabled"] = False
        self.budget.data["configPolicy"] = dict(self.config)
        self.budget.data["configDigest"] = resource.config_digest(self.config)
        self.budget.save()
        self.budget.lock.close()
        changed = dict(self.config, fullLevelEnabled=True)
        replacement = resource.Budget(changed, resource.config_digest(changed))
        self.addCleanup(replacement.lock.close)
        self.assertIn(token, replacement.data["leases"])
        self.assertEqual(replacement.data["compatibleConfigDigests"], [resource.config_digest(self.config)])


class RestartRPCTests(unittest.TestCase):
    def test_long_queue_wait_does_not_consume_outage_recovery_window(self):
        now = [0]
        def sleep(seconds):
            now[0] += seconds
        def disconnected(*args, **kwargs):
            if kwargs["op"] == "wait":
                now[0] += 300
                raise EOFError("owner restarted after a long queue hold")
            raise ConnectionRefusedError
        with mock.patch.object(resource.time, "monotonic", side_effect=lambda: now[0]), \
                mock.patch.object(resource.time, "sleep", side_effect=sleep), \
                mock.patch.object(resource, "rpc_once", side_effect=disconnected) as rpc:
            with self.assertRaises(resource.AdmissionWaitDisconnected):
                resource.rpc({}, "digest", wait=lambda: True, op="wait", token="a" * 32)
            self.assertEqual(now[0], 300)
            with self.assertRaisesRegex(resource.Refusal, "restart recovery"):
                resource.rpc({}, "digest", wait=lambda: True, op="acquire", token="a" * 32)
        self.assertEqual(now[0], 420)
        self.assertEqual(len(rpc.call_args_list), 62)
        self.assertTrue(all(call.kwargs["token"] == "a" * 32 for call in rpc.call_args_list))

    def test_cancelled_subscription_disconnect_does_not_reacquire(self):
        with mock.patch.object(resource, "rpc_once", side_effect=EOFError):
            with self.assertRaises(InterruptedError):
                resource.rpc({}, "digest", wait=lambda: False, op="wait", token="a" * 32)

    def test_retry_is_bounded_and_reuses_mutation_arguments(self):
        now = [0]
        def sleep(seconds):
            now[0] += seconds
        request = dict(op="bind", token="a" * 32, group={"pid": 123})
        with mock.patch.object(resource.time, "monotonic", side_effect=lambda: now[0]), \
                mock.patch.object(resource.time, "sleep", side_effect=sleep), \
                mock.patch.object(resource, "rpc_once", side_effect=ConnectionRefusedError) as rpc:
            with self.assertRaisesRegex(resource.Refusal, "restart recovery"):
                resource.rpc({}, "digest", wait=lambda: True, **request)
        self.assertEqual(now[0], 120)
        self.assertEqual(len(rpc.call_args_list), 61)
        self.assertTrue(all(call.kwargs["token"] == request["token"] and
                            call.kwargs["group"] == request["group"] for call in rpc.call_args_list))

    def test_explicit_refusal_is_not_retried(self):
        with mock.patch.object(resource, "rpc_once", side_effect=resource.Refusal("policy differs")) as rpc:
            with self.assertRaisesRegex(resource.Refusal, "policy differs"):
                resource.rpc({}, "digest", wait=lambda: True, op="acquire")
        self.assertEqual(rpc.call_count, 1)


if __name__ == "__main__":
    unittest.main(verbosity=2)
