#!/usr/bin/env python3
"""Ask a live Codex app-server which threads it still has loaded.

A Codex app (app-server) session has no process of its own: its tool shells
are direct children of the shared `codex app-server` daemon, which outlives
every session it hosts. The daemon's own `thread/loaded/list` is the session
liveness signal: a thread stays loaded while a client is attached, and the
daemon unloads it a short delay (Codex `thread_unload_delay_secs`) after its
last client leaves while it is idle.

Usage:
  fm-codex-threads.py loaded <socket> <server-pid> <thread-id>
      exit 0 when the thread is loaded, 1 when it is not.
  fm-codex-threads.py home <socket> <server-pid> <home> [<exclude-thread-id>]
      exit 0 when any other loaded thread's cwd is <home>, 1 when none is.

Exit 2 means the answer is unknown, and callers must then keep the lock held:
the socket is missing, not owned by this user, served by a process other than
<server-pid> (kernel peer credentials), slow, or speaking an unexpected
protocol. The transport is the daemon's control socket: WebSocket over a Unix
socket, JSON-RPC text frames. Only read-only requests are sent.
"""

import base64
import json
import os
import socket
import stat
import struct
import sys
import time

DEADLINE_SECONDS = 5.0
UNKNOWN = 2


class Unknown(Exception):
    pass


def peer_pid(sock):
    if sys.platform == "darwin":
        # SOL_LOCAL=0, LOCAL_PEERPID=2 (sys/un.h).
        return struct.unpack("i", sock.getsockopt(0, 2, 4))[0]
    if sys.platform.startswith("linux"):
        pid, _uid, _gid = struct.unpack("3i", sock.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))
        return pid
    raise Unknown("no peer credential support on " + sys.platform)


class Client:
    def __init__(self, path, server_pid, deadline):
        self.deadline = deadline
        try:
            info = os.stat(path)
        except OSError as err:
            raise Unknown(str(err)) from err
        if not stat.S_ISSOCK(info.st_mode) or info.st_uid != os.getuid():
            raise Unknown("not this user's socket")
        self.sock = socket.socket(socket.AF_UNIX)
        self.sock.settimeout(self.remaining())
        self.sock.connect(path)
        if peer_pid(self.sock) != server_pid:
            raise Unknown("socket is served by another process")
        key = base64.b64encode(os.urandom(16)).decode()
        self.sock.sendall((
            "GET / HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\n"
            "Connection: Upgrade\r\nSec-WebSocket-Key: %s\r\n"
            "Sec-WebSocket-Version: 13\r\n\r\n" % key).encode())
        head = b""
        while b"\r\n\r\n" not in head:
            head += self.read(1)
            if len(head) > 8192:
                raise Unknown("oversized handshake")
        if b" 101 " not in head.split(b"\r\n", 1)[0]:
            raise Unknown("websocket upgrade refused")
        self.next_id = 0
        self.call("initialize", {"clientInfo": {"name": "firstmate-session-lock", "version": "1"}})
        self.send({"method": "initialized"})

    def remaining(self):
        left = self.deadline - time.monotonic()
        if left <= 0:
            raise Unknown("deadline")
        return left

    def read(self, count):
        data = b""
        while len(data) < count:
            self.sock.settimeout(self.remaining())
            chunk = self.sock.recv(count - len(data))
            if not chunk:
                raise Unknown("connection closed")
            data += chunk
        return data

    def send(self, message):
        payload = json.dumps(message).encode()
        mask = os.urandom(4)
        if len(payload) < 126:
            header = bytes([0x81, 0x80 | len(payload)])
        elif len(payload) < 65536:
            header = bytes([0x81, 0x80 | 126]) + struct.pack(">H", len(payload))
        else:
            header = bytes([0x81, 0x80 | 127]) + struct.pack(">Q", len(payload))
        masked = bytes(byte ^ mask[i % 4] for i, byte in enumerate(payload))
        self.sock.settimeout(self.remaining())
        self.sock.sendall(header + mask + masked)

    def frame(self):
        first, second = self.read(2)
        length = second & 0x7F
        if length == 126:
            length = struct.unpack(">H", self.read(2))[0]
        elif length == 127:
            length = struct.unpack(">Q", self.read(8))[0]
        if length > 64 * 1024 * 1024:
            raise Unknown("oversized frame")
        mask = self.read(4) if second & 0x80 else b""
        payload = self.read(length)
        if mask:
            payload = bytes(byte ^ mask[i % 4] for i, byte in enumerate(payload))
        opcode = first & 0x0F
        if opcode == 8:
            raise Unknown("connection closed")
        if opcode == 9:
            return None
        if opcode != 1 or not first & 0x80:
            raise Unknown("unexpected frame")
        return json.loads(payload)

    def call(self, method, params):
        self.next_id += 1
        self.send({"id": self.next_id, "method": method, "params": params})
        while True:
            message = self.frame()
            if not isinstance(message, dict) or message.get("id") != self.next_id:
                continue
            if "result" not in message or not isinstance(message["result"], dict):
                raise Unknown("%s failed" % method)
            return message["result"]

    def loaded(self):
        ids, cursor = [], None
        while True:
            result = self.call("thread/loaded/list", {"cursor": cursor})
            data = result.get("data")
            if not isinstance(data, list) or not all(isinstance(item, str) for item in data):
                raise Unknown("malformed loaded list")
            ids.extend(data)
            cursor = result.get("nextCursor")
            if not cursor:
                return ids

    def cwd(self, thread_id):
        thread = self.call("thread/read", {"threadId": thread_id}).get("thread")
        if not isinstance(thread, dict) or not isinstance(thread.get("cwd"), str):
            raise Unknown("malformed thread")
        return thread["cwd"]


def canonical(path):
    return os.path.realpath(path)


def main(argv):
    if len(argv) < 5 or argv[1] not in ("loaded", "home"):
        sys.stderr.write(__doc__)
        return UNKNOWN
    mode, path, server_pid = argv[1], argv[2], argv[3]
    if not server_pid.isdigit():
        return UNKNOWN
    try:
        client = Client(path, int(server_pid), time.monotonic() + DEADLINE_SECONDS)
        loaded = client.loaded()
        if mode == "loaded":
            return 0 if argv[4] in loaded else 1
        home = canonical(argv[4])
        exclude = argv[5] if len(argv) > 5 else None
        for thread_id in loaded:
            if thread_id != exclude and canonical(client.cwd(thread_id)) == home:
                return 0
        return 1
    except (Unknown, OSError, ValueError, struct.error):
        return UNKNOWN


if __name__ == "__main__":
    sys.exit(main(sys.argv))
