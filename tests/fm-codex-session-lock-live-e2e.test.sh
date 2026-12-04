#!/usr/bin/env bash
# Live guard for a Codex app session's firstmate lock.
#
# A Codex app (app-server) session has no process of its own: the installed
# daemon runs every tool shell as its own direct child, and hands it
# CODEX_THREAD_ID. bin/fm-session-lock-lib.sh therefore records the daemon pid
# with the thread id beside it, and reads the session as alive only while the
# daemon still lists that thread as loaded. Every one of those facts is
# vendor-owned, so this guard drives the installed codex for real: a private
# daemon, real threads, and bin/fm-lock.sh run as each thread's own tool shell
# through thread/shellCommand. No model turn runs, so it spends no tokens and
# runs by default wherever codex is installed.
#
# It proves a live thread keeps the lock against a second thread of the same
# daemon, and that once the first thread's client leaves and the daemon unloads
# it, the second thread takes the lock while the daemon keeps running. A lock
# an older firstmate recorded against the bare daemon is reclaimed the same way.
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
fm_live_gate default-on FM_CODEX_SESSION_LOCK_LIVE codex python3

VERSION=$(codex --version 2>&1)
LAB=$(fm_test_tmproot fm-codex-session-lock-live)
# A Unix socket path must stay short (104 bytes on macOS), so CODEX_HOME, which
# holds the daemon's control socket, lives in its own short directory.
CODEX_DIR=$(mktemp -d /tmp/fmcl.XXXXXX) || fail "cannot create a short CODEX_HOME"
HOME_DIR="$LAB/home"
mkdir -p "$HOME_DIR/state"
HOME_DIR=$(cd "$HOME_DIR" && pwd -P)
SERVER=
DRIVER=
LAUNCHER=
WATCHDOG=
LAST_ASK=start
stop_pid() {  # <pid>: TERM, then KILL after five seconds; never an unbounded wait
  local n=0
  [ -n "$1" ] || return 0
  kill "$1" 2>/dev/null || return 0
  while kill -0 "$1" 2>/dev/null && [ "$n" -lt 50 ]; do sleep 0.1; n=$((n + 1)); done
  kill -KILL "$1" 2>/dev/null || true
}
cleanup_codex_lock() {
  [ -z "$WATCHDOG" ] || pkill -P "$WATCHDOG" 2>/dev/null || true
  stop_pid "$WATCHDOG"
  stop_pid "$DRIVER"
  stop_pid "$SERVER"
  stop_pid "$LAUNCHER"
  rm -rf "$CODEX_DIR"
  fm_test_cleanup
}
trap cleanup_codex_lock EXIT
# Every wait below is bounded, and this deadline bounds the whole run, so a hang
# fails with the step it stopped at instead of holding a test slot.
DEADLINE=${FM_CODEX_SESSION_LOCK_DEADLINE:-300}
trap 'fail "Codex $VERSION: passed the ${DEADLINE}s deadline; last driver command: $LAST_ASK"' TERM
(sleep "$DEADLINE"; kill -TERM $$) 2>/dev/null &
WATCHDOG=$!

# A short unload delay keeps the test fast; the shipped default unloads an idle
# thread with no client within about a minute.
(cd "$LAB" && exec env -u CLAUDE_PID -u CLAUDE_CODE_SESSION_ID -u CODEX_THREAD_ID \
  CODEX_HOME="$CODEX_DIR" codex -c thread_unload_delay_secs=1 app-server --listen unix://) \
  > "$LAB/server.out" 2> "$LAB/server.err" &
LAUNCHER=$!
SOCKET="$CODEX_DIR/app-server-control/app-server-control.sock"
i=0
while [ ! -S "$SOCKET" ] && [ "$i" -lt 200 ]; do sleep 0.05; i=$((i + 1)); done
[ -S "$SOCKET" ] || fail "Codex $VERSION: the daemon never opened $SOCKET: $(cat "$LAB/server.err")"

# The control-socket client: one WebSocket connection per named client, so a
# client can leave while another stays. Commands arrive one per line; each
# reply is one line.
cat > "$LAB/driver.py" <<'PY'
import base64, json, os, socket, struct, sys
SOCK = sys.argv[1]
class Conn:
    def __init__(s):
        s.s = socket.socket(socket.AF_UNIX); s.s.connect(SOCK); s.s.settimeout(30)
        key = base64.b64encode(os.urandom(16)).decode()
        s.s.sendall(("GET / HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                     "Sec-WebSocket-Key: %s\r\nSec-WebSocket-Version: 13\r\n\r\n" % key).encode())
        head = b""
        while b"\r\n\r\n" not in head: head += s.read(1)
        s.n = 0
        s.call("initialize", {"clientInfo": {"name": "fm-lock-live", "version": "0"}})
        s.send({"method": "initialized"})
    def read(s, n):
        b = b""
        while len(b) < n:
            c = s.s.recv(n - len(b))
            if not c: raise EOFError
            b += c
        return b
    def send(s, o):
        d = json.dumps(o).encode(); m = os.urandom(4)
        h = bytes([0x81]) + (bytes([0x80 | len(d)]) if len(d) < 126 else bytes([0x80 | 126]) + struct.pack(">H", len(d)))
        s.s.sendall(h + m + bytes(b ^ m[i % 4] for i, b in enumerate(d)))
    def call(s, method, params):
        s.n += 1; s.send({"id": s.n, "method": method, "params": params})
        while True:
            h = s.read(2); n = h[1] & 0x7f
            if n == 126: n = struct.unpack(">H", s.read(2))[0]
            elif n == 127: n = struct.unpack(">Q", s.read(8))[0]
            o = json.loads(s.read(n)) if h[0] & 0x0f == 1 else None
            if isinstance(o, dict) and o.get("id") == s.n:
                if "result" not in o: raise RuntimeError(json.dumps(o))
                return o["result"]
conns, threads = {}, {}
for line in sys.stdin:
    word = line.rstrip("\n").split(" ", 2)
    try:
        if word[0] == "start":
            conns[word[1]] = Conn()
            threads[word[1]] = conns[word[1]].call("thread/start", {"cwd": word[2], "ephemeral": True})["thread"]["id"]
            print(threads[word[1]], flush=True)
        elif word[0] == "shell":
            conns[word[1]].call("thread/shellCommand", {"threadId": threads[word[1]], "command": word[2]})
            print("ok", flush=True)
        elif word[0] == "close":
            conns.pop(word[1]).s.close(); print("ok", flush=True)
        elif word[0] == "loaded":
            print(" ".join(Conn().call("thread/loaded/list", {})["data"]) or "-", flush=True)
    except Exception as err:
        print("error " + str(err).replace("\n", " "), flush=True)
PY
mkfifo "$LAB/to-driver" "$LAB/from-driver"
# Open both FIFOs read-write before the driver starts. A read-write open never
# blocks, while a one-way open waits for the other end, and the driver and this
# shell opening their ends in opposite orders deadlocked here.
exec 8<> "$LAB/from-driver" 9<> "$LAB/to-driver"
python3 -I "$LAB/driver.py" "$SOCKET" < "$LAB/to-driver" > "$LAB/from-driver" 2> "$LAB/driver.err" &
DRIVER=$!
ask() {  # <command line>; prints the driver's reply
  local reply
  LAST_ASK=$1
  printf '%s\n' "$1" >&9
  IFS= read -r -t 30 -u 8 reply || fail "Codex $VERSION: no driver reply to '$1': $(cat "$LAB/driver.err")"
  case "$reply" in error*) fail "Codex $VERSION: '$1' failed: $reply" ;; esac
  printf '%s\n' "$reply"
}

SERVER=$(pgrep -P "$LAUNCHER" 2>/dev/null | head -1)
[ -n "$SERVER" ] || SERVER=$LAUNCHER
# npm puts a node shim above the native daemon; the tool shell's parent is the
# native process, which must be what the lock records.
step=0
# lock_in <client> <expected rc> <what>: run bin/fm-lock.sh as that thread's
# own tool shell and check its exit code.
lock_in() {
  local out rc
  step=$((step + 1))
  out="$LAB/step-$step"
  ask "shell $1 FM_HOME='$HOME_DIR' bash '$ROOT/bin/fm-lock.sh' > '$out.out' 2>&1; echo \$? > '$out.rc.tmp'; ps -o ppid= -p \$\$ > '$out.ppid'; mv '$out.rc.tmp' '$out.rc'" > /dev/null
  i=0
  while [ ! -f "$out.rc" ] && [ "$i" -lt 600 ]; do sleep 0.05; i=$((i + 1)); done
  [ -f "$out.rc" ] || fail "Codex $VERSION: $3: the tool shell never finished"
  rc=$(cat "$out.rc")
  [ "$rc" = "$2" ] || fail "Codex $VERSION: $3: fm-lock.sh exited $rc, expected $2: $(cat "$out.out")"
  LAST_SHELL_PARENT=$(tr -d ' ' < "$out.ppid")
}
wait_unloaded() {  # <thread-id>
  local loaded
  i=0
  while [ "$i" -lt 60 ]; do
    loaded=$(ask loaded)
    case " $loaded " in *" $1 "*) ;; *) return 0 ;; esac
    sleep 0.5
    i=$((i + 1))
  done
  fail "Codex $VERSION: the daemon never unloaded thread $1 after its client left"
}

first=$(ask "start first $HOME_DIR")
second=$(ask "start second $HOME_DIR")
lock_in first 0 "the first Codex app thread could not take a free lock"
daemon=$LAST_SHELL_PARENT
[ "$(sed -n 1p "$HOME_DIR/state/.lock")" = "$daemon" ] \
  || fail "Codex $VERSION: the lock does not record the daemon that parents the tool shell"
[ "$(sed -n 1p "$HOME_DIR/state/.lock-session")" = "codex-thread:$first" ] \
  || fail "Codex $VERSION: the lock does not record the first thread: $(cat "$HOME_DIR/state/.lock-session")"
pass "Codex $VERSION: a Codex app thread's tool shell is the daemon's own child, and the lock records the daemon with that thread"

lock_in second 1 "a second thread of the same live daemon took a live thread's lock"
lock_in first 0 "the first thread lost its own live lock"
pass "Codex $VERSION: a live Codex app thread keeps its lock against another thread of the same daemon"

ask "close first" > /dev/null
wait_unloaded "$first"
kill -0 "$daemon" 2>/dev/null || fail "Codex $VERSION: the daemon exited with its client, making recovery vacuous"
FM_HOME="$HOME_DIR" bash "$ROOT/bin/fm-lock.sh" status > "$LAB/status.out"
grep -q 'lock: stale' "$LAB/status.out" || fail "Codex $VERSION: an unloaded thread's lock still reads $(cat "$LAB/status.out")"
lock_in second 0 "the next thread could not take an exited thread's lock while the daemon lives"
[ "$(sed -n 1p "$HOME_DIR/state/.lock-session")" = "codex-thread:$second" ] \
  || fail "Codex $VERSION: the successor did not record its own thread"
pass "Codex $VERSION: once a thread's client leaves, the next thread takes the lock while the daemon keeps running"

# An older firstmate recorded the bare daemon. A live thread at this home keeps
# it held for everyone else; the thread that is this home's only session takes
# it; with no thread left, it is stale.
printf '%s\n' "$daemon" > "$HOME_DIR/state/.lock"
rm -f "$HOME_DIR/state/.lock-session" "$HOME_DIR/state/.lock-identity"
FM_HOME="$HOME_DIR" CODEX_HOME="$CODEX_DIR" bash "$ROOT/bin/fm-lock.sh" status > "$LAB/legacy-held.out"
grep -q 'lock: held' "$LAB/legacy-held.out" || fail "Codex $VERSION: a daemon lock lost its live thread: $(cat "$LAB/legacy-held.out")"
lock_in second 0 "the home's only thread could not take over a daemon-recorded lock"
ask "close second" > /dev/null
wait_unloaded "$second"
printf '%s\n' "$daemon" > "$HOME_DIR/state/.lock"
rm -f "$HOME_DIR/state/.lock-session" "$HOME_DIR/state/.lock-identity"
FM_HOME="$HOME_DIR" CODEX_HOME="$CODEX_DIR" bash "$ROOT/bin/fm-lock.sh" status > "$LAB/legacy-stale.out"
grep -q 'lock: stale' "$LAB/legacy-stale.out" || fail "Codex $VERSION: a daemon lock with no thread left reads $(cat "$LAB/legacy-stale.out")"
pass "Codex $VERSION: a lock recorded against the bare daemon frees once no thread is loaded at the home"
