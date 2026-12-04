"""Stand-in Codex app-server for tests/fm-session-lock-ancestry.test.sh.

Started as `codex app-server --listen unix://<socket>` (the test sets argv[0]),
so the process table shows the same shape as the real daemon. Like the real
daemon, it runs each thread's tool shell as its own direct child with
CODEX_THREAD_ID set, and answers initialize, thread/loaded/list, and
thread/read over WebSocket JSON-RPC on its Unix control socket. The installed
daemon's behavior is pinned by tests/fm-codex-session-lock-live-e2e.test.sh.

Control files in <dir>, each consumed once:
  run-<n>      "<thread-id> <cwd>" then a newline and a shell command. Loads the
               thread and runs the command; writes run-<n>.rc and run-<n>.out.
  unload-<id>  unloads that thread, as the daemon does after its client leaves.
  stop         exits.
"""

import base64
import hashlib
import json
import os
import socket
import struct
import subprocess
import sys
import threading
import time

DIR = sys.argv[sys.argv.index("--fixture-dir") + 1]
SOCK = sys.argv[sys.argv.index("--listen") + 1][len("unix://"):]
loaded = {}
lock = threading.Lock()


def read(conn, count):
    data = b""
    while len(data) < count:
        chunk = conn.recv(count - len(data))
        if not chunk:
            raise EOFError
        data += chunk
    return data


def send(conn, message):
    payload = json.dumps(message).encode()
    if len(payload) < 126:
        header = bytes([0x81, len(payload)])
    else:
        header = bytes([0x81, 126]) + struct.pack(">H", len(payload))
    conn.sendall(header + payload)


def serve(conn):
    try:
        head = b""
        while b"\r\n\r\n" not in head:
            head += read(conn, 1)
        key = [line.split(b":", 1)[1].strip() for line in head.split(b"\r\n")
               if line.lower().startswith(b"sec-websocket-key:")][0]
        accept = base64.b64encode(hashlib.sha1(key + b"258EAFA5-E914-47DA-95CA-C5AB0DC85B11").digest())
        conn.sendall(b"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n"
                     b"Connection: Upgrade\r\nSec-WebSocket-Accept: " + accept + b"\r\n\r\n")
        while True:
            first, second = read(conn, 2)
            length = second & 0x7F
            if length == 126:
                length = struct.unpack(">H", read(conn, 2))[0]
            mask = read(conn, 4)
            payload = bytes(b ^ mask[i % 4] for i, b in enumerate(read(conn, length)))
            if first & 0x0F == 8:
                return
            message = json.loads(payload)
            if "id" not in message:
                continue
            params = message.get("params") or {}
            with lock:
                if message["method"] == "initialize":
                    result = {"userAgent": "fixture"}
                elif message["method"] == "thread/loaded/list":
                    result = {"data": sorted(loaded), "nextCursor": None}
                elif message["method"] == "thread/read" and params.get("threadId") in loaded:
                    result = {"thread": {"id": params["threadId"], "cwd": loaded[params["threadId"]]}}
                else:
                    send(conn, {"id": message["id"], "error": {"code": -32600, "message": "unsupported"}})
                    continue
            send(conn, {"id": message["id"], "result": result})
    except (EOFError, OSError, ValueError, IndexError):
        pass
    finally:
        conn.close()


def accept_loop(server):
    while True:
        conn, _ = server.accept()
        threading.Thread(target=serve, args=(conn,), daemon=True).start()


def run(path, rc_path, out_path):
    with open(path) as handle:
        header, command = handle.read().split("\n", 1)
    thread_id, cwd = header.split(" ", 1)
    with lock:
        loaded[thread_id] = cwd
    env = dict(os.environ, CODEX_THREAD_ID=thread_id)
    with open(out_path, "w") as out:
        rc = subprocess.call(["bash", "-c", command], cwd=cwd, env=env, stdout=out, stderr=subprocess.STDOUT)
    with open(rc_path + ".tmp", "w") as handle:
        handle.write("%d\n" % rc)
    os.rename(rc_path + ".tmp", rc_path)


def main():
    server = socket.socket(socket.AF_UNIX)
    server.bind(SOCK)
    server.listen(16)
    threading.Thread(target=accept_loop, args=(server,), daemon=True).start()
    with open(os.path.join(DIR, "daemon.pid.tmp"), "w") as handle:
        handle.write("%d\n" % os.getpid())
    os.rename(os.path.join(DIR, "daemon.pid.tmp"), os.path.join(DIR, "daemon.pid"))
    deadline = time.time() + 300
    while time.time() < deadline and not os.path.exists(os.path.join(DIR, "stop")):
        for name in sorted(os.listdir(DIR)):
            path = os.path.join(DIR, name)
            if name.startswith("run-") and name.count(".") == 0:
                os.rename(path, path + ".taken")
                threading.Thread(target=run, args=(path + ".taken", path + ".rc", path + ".out"),
                                 daemon=True).start()
            elif name.startswith("unload-"):
                with lock:
                    loaded.pop(name[len("unload-"):], None)
                os.remove(path)
        time.sleep(0.05)
    os.unlink(SOCK)


main()
