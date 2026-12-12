#!/usr/bin/env python3
"""Owned daemon/session acceptance: daemon process, PTY clients, offline approval.

Build interface: python3 tests/product/daemon_mock.py /absolute/path/thin
Focused project-routing case: python3 tests/product/daemon_mock.py --cd /absolute/path/thin

Everything here is an owned fixture, never a stub of the product:

* a temporary HOME/projects/XDG_RUNTIME_DIR tree (0700) created by this script,
* one literal 127.0.0.1 Chat/SSE server whose responses are gated by this script,
* an inline fake key inside the owned config (0600), no environment credential,
* real `thin` processes: an explicit `--daemon` and bare PTY clients,
* one owned background service per daemon-reclaim case (bound 127.0.0.1:0, its
  own pid/port marker file) so SIGTERM convergence is observed on a real port.

Isolation rules:
* HOME, XDG_RUNTIME_DIR, XDG_CONFIG_HOME/CACHE/STATE/DATA and TMPDIR are inside
  the owned workspace; the fixture never reads /root/.thin or any user config.
* Only loopback HTTP is used; nothing listens on or touches a real SSH port.
* Only PIDs this script created are signalled. Teardown never calls pkill, never
  scans the whole process table, and never re-signals an already reaped PID.
* The wrong-endpoint fixture occupies only its owned `thin/daemon.sock`;
  it does not encode private IPC frames. Session identity and project routing
  are checked against real checkpoints and their discovery records.

Coverage (one case per user-visible requirement):
1. Bare `thin` works independently in cwd without starting a daemon. A wrong
   control endpoint fails closed instead. Retired flags are rejected.
2. With a daemon, bare `thin` auto-connects in its cwd. After SIGHUP to the
   frontend, the worker finishes the gated POST; a client launched elsewhere
   can select the completed conversation in `/resume` without new inference.
3. One writable console: listing and Esc on the original busy view do not
   stop its task. Selecting it from a second launcher refuses without
   replacing either view; both controllers remain independently usable.
4. an offline dangerous `rm` stays pending with no client (the owned
   fixture survives), and a reattached console sees the full approval popup,
   approves it explicitly, and the side effect happens exactly once.
5. daemon SIGTERM cancels workers and owned background services: daemon, worker
   and service PIDs converge, the service port closes, no stale endpoint keeps
   accepting, and artifact permissions stay private (0700/0600). The owned
   service of this case exits only after a delay following TERM, so the daemon
   must wait for the worker's own cleanup budget instead of killing that worker
   in a fixed short grace.
6. Piped `--sessions` observes only this daemon's workers (including detached
   and unresponsive ones), without taking the console or starting a turn. An
   old daemon without listing support is rejected immediately after hello.
7. `--continue` reattaches the original worker after hangup. Neither spelling
   opens a TUI for missing local history or takes an occupied console.

Nothing here is claimed to pass: this file is pre-written against the approved
CLI/ownership contract and is only executed by the merged backend/UI/CLI.
"""
import errno
import fcntl
import hashlib
import http.server
import json
import os
from pathlib import Path
import pty
import re
import select
import shlex
import signal
import socket
import stat as stmod
import struct
import subprocess
import sys
import tempfile
import termios
import threading
import time

from composer_fixture import SPINNERS, empty_at, prefix
from pty_title import assert_title_contract, title_end
from suggestion_fixture import Suggestions

ACK = b'\x1b[?25h'
SYNC_BEGIN = b'\x1b[?2026h'
FRAME_END = b'\x1b[?2026l' + ACK
CSI = re.compile(rb'\x1b\[([0-9;?]*)([@-~])')
SESSION_NAME = re.compile(r'^([0-9a-f]{32})\.session$')
CONTEXT_PREFIX = '[Context material'

KEY = 'owned-daemon-fixture-key-never-logged'
REDACTED_KEY = '<owned-fake-key>'
DIAG_BOUND = 6144
DIAG_TAIL_LINES = 8
DIAG_TAIL_CHARS = 480
ANSI_TEXT = re.compile(r'\x1b\[[0-9;?]*[@-~]|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)|\x1b[@-~]')
MODEL = 'fixture-model'
BOUND = 4 * 1024 * 1024
CONTROLLER_TIMEOUT = 90

DETACH_PROMPT = 'daemon-detach-prompt-marker'
DETACH_ANSWER = 'daemon-detach-answer-marker'
CONTROLLER_PROMPT = 'daemon-controller-prompt'
CONTROLLER_ANSWER = 'daemon-controller-answer'
APPROVAL_PROMPT = 'daemon-approval-prompt'
APPROVAL_ANSWER = 'daemon-approval-answer'
SERVICE_PROMPT = 'daemon-owned-service-prompt'
SERVICE_ANSWER = 'daemon-owned-service-answer'

# Case 7 verifies cooperative service cleanup within the default one-second
# TERM grace. A completion marker proves the handler finished before daemon
# exit, rather than accepting an early forced kill. A separate Supervisor
# regression is assigned to cover a worker beyond the old 3s watchdog.
SERVICE_STOP_DELAY = 0.5

SERVICE_SOURCE = '''\
import os, signal, socket, sys, time
marker, tag = sys.argv[1], sys.argv[2]

def _stopping(signum, frame):
    started = time.monotonic_ns()
    time.sleep(@STOP_DELAY@)
    completed = time.monotonic_ns()
    with open(marker + '.completed', 'w') as handle:
        handle.write('%d %d %d\\n' % (os.getpid(), started, completed))
    os._exit(0)

signal.signal(signal.SIGTERM, _stopping)
srv = socket.socket()
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(('127.0.0.1', 0))
srv.listen(16)
port = srv.getsockname()[1]
print('SERVICE-%s-READY %d' % (tag, port), flush=True)
tmp = marker + '.tmp'
with open(tmp, 'w') as handle:
    handle.write('%d %d\\n' % (os.getpid(), port))
os.replace(tmp, marker)
while True:
    conn, _ = srv.accept()
    try:
        conn.recv(4096)
        body = ('SERVICE-%s-OK' % tag).encode()
        conn.sendall(b'HTTP/1.1 200 OK\\r\\nContent-Length: ' + str(len(body)).encode()
                     + b'\\r\\nConnection: close\\r\\n\\r\\n' + body)
    except OSError:
        pass
    finally:
        conn.close()
'''.replace('@STOP_DELAY@', repr(SERVICE_STOP_DELAY))

SERVICE_SCRIPT = 'owned_service.py'
SERVICE_MARKER = 'daemon-svc.marker'


# ---------------------------------------------------------------------------
# Bounded VT subset: the product runs a main-buffer TUI, never alt screen.
# ---------------------------------------------------------------------------

class Screen:
    def __init__(self, columns, rows=30, basename='project'):
        self.basename = basename
        self.columns = columns
        self.rows = rows
        self.grid = [[' '] * columns for _ in range(rows)]
        self.history = []
        self.row = self.col = 0
        self.wrap_pending = False
        self.pending = b''

    def down(self):
        if self.row == self.rows - 1:
            self.history.append(''.join(self.grid.pop(0)))
            assert len(self.history) < 4096
            self.grid.append([' '] * self.columns)
        else:
            self.row += 1

    def feed(self, data):
        self.pending += data
        data = self.pending
        i = 0
        while i < len(data):
            b = data[i]
            if b == 27:
                if data.startswith(b'\x1b]', i):
                    end = title_end(data, i)
                    if end is None:
                        break
                    if data[end - 1] == 7:  # A completed title follows /cd and cross-project /resume.
                        self.basename = data[i + 4:end - 1].decode()
                    i = end
                    continue
                m = CSI.match(data, i)
                if not m:
                    if data[i:i + 2] == b'\x1b[' or i + 1 == len(data):
                        break
                    i += 2
                    continue
                args, final = m.groups()
                assert final not in (b'H', b'f', b'J', b'r'), 'fullscreen operation'
                assert not (final in (b'h', b'l') and
                            any(x in args.split(b';') for x in (b'?1049', b'?1047', b'?47')))
                n = int(args) if args.isdigit() else 1
                if final in (b'A', b'B', b'C', b'D', b'K', b'M'):
                    self.wrap_pending = False
                if final == b'A':
                    self.row = max(0, self.row - n)
                elif final == b'B':
                    self.row = min(self.rows - 1, self.row + n)
                elif final == b'C':
                    self.col = min(self.columns - 1, self.col + n)
                elif final == b'D':
                    self.col = max(0, self.col - n)
                elif final == b'K':
                    self.grid[self.row][self.col:] = [' '] * (self.columns - self.col)
                elif final == b'M':
                    for _ in range(n):
                        self.grid.pop(self.row)
                        self.grid.append([' '] * self.columns)
                i = m.end()
                continue
            glyph = chr(b)
            if b == 0xe2:
                if len(data) - i < 3:
                    break
                token = data[i:i + 3]
                if token in ('—'.encode(), '✓'.encode(), '✗'.encode(), '↳'.encode()) or (token[1] == 0xa0 and 0x80 <= token[2] <= 0xbf):
                    glyph, b = token.decode(), 32
                    i += 2
            elif b == 0xc2:
                if len(data) - i < 2:
                    break
                token = data[i:i + 2]
                if token in ('¥'.encode(), '·'.encode()):
                    glyph, b = token.decode(), 32
                    i += 1
            i += 1
            if b in (8, 10, 13):
                self.wrap_pending = False
            if b == 13:
                self.col = 0
            elif b == 10:
                self.down()
            elif b == 8:
                self.col = max(0, self.col - 1)
            elif 32 <= b < 127:
                # A printable after the rightmost cell wraps; SGR alone does not.
                if self.wrap_pending:
                    self.down()
                    self.col = 0
                self.grid[self.row][self.col] = glyph
                self.wrap_pending = self.col == self.columns - 1
                if not self.wrap_pending:
                    self.col += 1
        self.pending = data[i:]

    def text(self):
        rows = self.history[-400:] + [''.join(row) for row in self.grid]
        return '\n'.join(rows)

    def assert_mode(self, expected):
        # Count transcript rows, not raw writes: sparse frame redraws may
        # repaint the same row without appending a second notice.
        rows = self.history + [''.join(row) for row in self.grid]
        assert [row.rstrip() for row in rows if 'Mode:' in row] == ['Mode: ' + expected]

    def tail(self, rows=4):
        return [''.join(row).rstrip() for row in self.grid[-rows:]]

    def idle(self):
        """True only on the cursor row of a settled, empty composer.

        §3.3 floats the composer at the current tail location, so it owns the
        cursor row and not necessarily the physical bottom row: read the cursor,
        never `grid[-1]`. A stale completed prompt further up, a transcript row
        that merely ends with `>`, a modal editor line (Search>/Settings>/
        Address>/Provider>/API key>) and the busy spinner are all rejected.
        """
        if not 0 <= self.row < self.rows:
            return False
        column = min(max(self.col, 0), self.columns)
        line = ''.join(self.grid[self.row])
        return empty_at(line, column, self.prefix()) or empty_at(line, column, '> ')

    def prefix(self, marker=''):
        return prefix(self.columns, self.basename, marker=marker)

    def busy(self):
        line = ''.join(self.grid[self.row])
        return any(empty_at(line, self.col, self.prefix(ch)) for ch in SPINNERS)


# ---------------------------------------------------------------------------
# Owned children: PTY clients and the headless daemon
# ---------------------------------------------------------------------------

class Child:
    def __init__(self, app, args, cwd, env, label, log_dir=None,
                 pty_mode=True, columns=110, rows=30):
        self.label = label
        self.pty_mode = pty_mode
        self.capture = bytearray()
        self.screen = Screen(columns, rows, Path(cwd).name) if pty_mode else None
        self.master = self.slave = None
        self.logs = []
        self.baseline = None
        command = [app] + list(args)
        if pty_mode:
            self.master, self.slave = pty.openpty()
            fcntl.ioctl(self.slave, termios.TIOCSWINSZ,
                        struct.pack('HHHH', rows, columns, 0, 0))
            self.baseline = termios.tcgetattr(self.slave)

            def child_setup():
                os.setsid()
                fcntl.ioctl(0, termios.TIOCSCTTY, 0)

            self.proc = subprocess.Popen(command, cwd=str(cwd), stdin=self.slave,
                                         stdout=self.slave, stderr=self.slave,
                                         preexec_fn=child_setup, env=env)
        else:
            assert log_dir is not None
            out = open(str(Path(log_dir) / (label + '.out.log')), 'w+b')
            err = open(str(Path(log_dir) / (label + '.err.log')), 'w+b')
            self.logs = [out, err]
            self.proc = subprocess.Popen(command, cwd=str(cwd), stdin=subprocess.DEVNULL,
                                         stdout=out, stderr=err, env=env,
                                         start_new_session=True)

    # -- output ------------------------------------------------------------
    def _absorb(self, data):
        if not data:
            return
        self.capture.extend(data)
        assert len(self.capture) <= BOUND, '%s pty output bound' % self.label
        self.screen.feed(data)

    def _read(self):
        try:
            data = os.read(self.master, 65536)
        except OSError as error:
            if error.errno != errno.EIO:
                raise
            data = b''
        self._absorb(data)
        return bool(data)

    def pump(self, seconds):
        deadline = time.monotonic() + seconds
        while True:
            remaining = deadline - time.monotonic()
            if remaining <= 0 or self.master is None:
                return
            ready, _, _ = select.select([self.master], [], [], min(0.05, remaining))
            if ready:
                self._read()

    def drain(self):
        if self.master is None:
            return
        while True:
            ready, _, _ = select.select([self.master], [], [], 0)
            if not ready:
                return
            self._read()

    def text(self):
        return self.capture.decode('utf-8', 'replace')

    def screen_text(self):
        assert self.screen is not None
        return self.screen.text()

    def log_text(self):
        chunks = []
        for handle in self.logs:
            handle.flush()
            try:
                size = os.fstat(handle.fileno()).st_size
                handle.seek(0)
                chunks.append(handle.read(min(size, 256 * 1024)).decode('utf-8', 'replace'))
            except OSError:
                pass
        return '\n'.join(chunks)

    # -- frames ------------------------------------------------------------
    def mark(self):
        return len(self.capture)

    def frame_after(self, offset, marker=b''):
        tail = bytes(self.capture[offset:])
        end = tail.rfind(FRAME_END)
        begin = tail.rfind(SYNC_BEGIN)
        if not tail.endswith(FRAME_END) or not (0 <= begin < end) or b'\x18' in tail[begin:end]:
            return False
        if marker and marker not in tail[:end]:
            return False
        return True

    def idle_after(self, offset, marker=b''):
        return self.frame_after(offset, marker) and self.screen.idle()

    def frames(self):
        return self.capture.count(FRAME_END)

    # -- driving -----------------------------------------------------------
    def pump_until(self, predicate, label, timeout=30, guard=None):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if guard is not None:
                guard()
            if predicate():
                return
            ready, _, _ = select.select([self.master], [], [],
                                        min(0.05, max(0.0, deadline - time.monotonic())))
            if ready:
                self._read()
            if self.proc.poll() is not None and not predicate():
                self.drain()
                raise AssertionError(
                    '%s exited early during %s (code %r); tail=%r' %
                    (self.label, label, self.proc.returncode,
                     self.screen.tail() if self.screen else self.log_text()[-800:]))
        raise AssertionError('%s wait expired: %s; exit=%r screen=%r' %
                             (self.label, label, self.proc.poll(),
                              self.screen.tail() if self.screen else self.log_text()[-800:]))

    def send(self, data):
        assert self.master is not None
        offset = 0
        while offset < len(data):
            try:
                offset += os.write(self.master, data[offset:])
            except OSError as error:
                if error.errno in (errno.EINTR, errno.EAGAIN):
                    continue
                raise

    def send_line(self, text):
        assert '\n' not in text and '\r' not in text
        self.send(text.encode() + b'\r')

    # -- lifecycle ---------------------------------------------------------
    def kill(self):
        """SIGKILL this exact owned child; used to simulate a dropped front end."""
        if self.proc.poll() is None:
            self.proc.kill()

    def terminate(self):
        if self.proc.poll() is None:
            self.proc.terminate()

    def wait(self, timeout=20):
        return self.proc.wait(timeout=timeout)

    def wait_exit(self, label, timeout=20):
        try:
            return self.proc.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            raise AssertionError('%s did not exit during %s' % (self.label, label))

    def assert_termios_restored(self):
        assert self.slave is not None
        assert termios.tcgetattr(self.slave) == self.baseline, \
            '%s did not restore terminal attributes' % self.label

    def close(self):
        if self.master is not None:
            try:
                os.close(self.master)
            except OSError:
                pass
            self.master = None
        if self.slave is not None:
            try:
                os.close(self.slave)
            except OSError:
                pass
            self.slave = None
        for handle in self.logs:
            try:
                handle.close()
            except OSError:
                pass
        self.logs = []

    def cleanup(self):
        # Never signal a reaped PID: poll() is the only ownership proof here.
        if self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait(timeout=5)
        self.close()


# ---------------------------------------------------------------------------
# Wire helpers
# ---------------------------------------------------------------------------

def message_text(message):
    text = message.get('content')
    if isinstance(text, list):
        text = ''.join(part.get('text', '') for part in text if isinstance(part, dict))
    return text if isinstance(text, str) else ''


def real_users(body):
    """Only canonical user turns; environment/Memory context is not a turn."""
    out = []
    for message in body.get('messages') or []:
        if message.get('role') != 'user':
            continue
        text = message_text(message)
        if text.startswith(CONTEXT_PREFIX):
            continue
        out.append(text)
    return out


def tool_history(body):
    calls, results = [], {}
    for message in body.get('messages') or []:
        for call in message.get('tool_calls') or []:
            calls.append({'id': call['id'], 'name': call['function']['name'],
                          'arguments': call['function']['arguments']})
        if message.get('role') == 'tool':
            results[message.get('tool_call_id')] = message.get('content')
    return calls, results


def tool_call(call_id, name, args):
    return {'kind': 'tool', 'calls': [{'id': call_id, 'name': name, 'args': args}]}


def text_answer(text):
    return {'kind': 'text', 'text': text}


# ---------------------------------------------------------------------------
# Owned 127.0.0.1 Chat/SSE model server with gateable plans
# ---------------------------------------------------------------------------

class ModelFixture:
    def __init__(self, plan):
        self.plan = plan
        self.suggestions = Suggestions()
        self.bodies = []
        self.lock = threading.Lock()
        self.failed = None
        self.url = None
        outer = self

        class Handler(http.server.BaseHTTPRequestHandler):
            # HTTP/1.0 with Connection: close: the SSE body is closed after
            # [DONE] instead of relying on chunk framing this fixture omits.
            def log_message(self, *_):
                pass

            def do_GET(self):
                outer.failed = AssertionError('unexpected metadata/network GET')
                self.send_error(500)

            def do_POST(self):
                outer.handle(self)

        class Server(http.server.ThreadingHTTPServer):
            daemon_threads = True
            allow_reuse_address = True

        # Keep the address owned from reservation through activation: a bound
        # TCP socket refuses connects until start() listens on that same fd.
        self.server = Server(('127.0.0.1', 0), Handler, bind_and_activate=False)
        try:
            self.server.server_bind()
        except BaseException:
            self.server.server_close()
            raise
        self.url = 'http://127.0.0.1:%d/v1' % self.server.server_port
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)

    def start(self):
        self.server.server_activate()
        self.thread.start()
        return self.url

    def check(self):
        if self.failed is not None:
            raise self.failed

    def stop(self):
        try:
            if self.thread.is_alive():
                self.server.shutdown()
                self.thread.join(timeout=10)
        finally:
            self.server.server_close()

    def snapshot(self):
        with self.lock:
            return list(self.bodies)

    def count(self, prompt=None):
        bodies = self.snapshot()
        if prompt is None:
            return len(bodies)
        return sum(1 for body in bodies if prompt in real_users(body))

    def wait_prompt(self, prompt, timeout=30, progress=None):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if progress is not None:
                progress()
            self.check()
            if self.count(prompt) > 0:
                return
            time.sleep(0.02)
        raise AssertionError('model never received %r' % prompt)

    def handle(self, handler):
        try:
            length = int(handler.headers['Content-Length'])
            assert length <= 512 * 1024, 'request byte bound'
            body = json.loads(handler.rfile.read(length))
            assert handler.path.endswith('/chat/completions'), 'chat wire only: %r' % handler.path
            assert handler.headers.get('Authorization') == 'Bearer ' + KEY, 'owned key header'
            assert body.get('model') == MODEL, 'owned model id'
            assert body.get('stream') is True, 'all model requests must stream'
            assert body.get('messages'), 'messages required'
            # Bypass even subclass emitters (subscription/backpressure gates).
            if self.suggestions.reply(handler, body):
                return
            assert body.get('tools'), 'real inference POST declares the product tool schema'
            with self.lock:
                self.bodies.append(body)
            value = self.plan(body)
            if value['kind'] == 'text':
                self.suggestions.complete(body)
            self.emit(handler, value)
        except Exception as error:  # noqa: BLE001 - runner reports it
            self.failed = error
            try:
                handler.send_error(500)
            except Exception:  # noqa: BLE001
                pass

    def emit(self, handler, value):
        handler.send_response(200)
        handler.send_header('Content-Type', 'text/event-stream')
        handler.send_header('Cache-Control', 'no-cache')
        handler.send_header('Connection', 'close')
        handler.close_connection = True
        handler.end_headers()
        if value['kind'] == 'tool':
            delta = {'tool_calls': []}
            for index, call in enumerate(value['calls']):
                delta['tool_calls'].append({
                    'index': index, 'id': call['id'], 'type': 'function',
                    'function': {'name': call['name'],
                                 'arguments': json.dumps(call['args'])}})
            finish = 'tool_calls'
        else:
            delta, finish = {'content': value['text']}, 'stop'
        frames = [
            {'choices': [{'index': 0, 'delta': delta, 'finish_reason': None}]},
            {'choices': [{'index': 0, 'delta': {}, 'finish_reason': finish}],
             'usage': {'prompt_tokens': 120, 'completion_tokens': 8, 'total_tokens': 128}},
        ]
        for frame in frames:
            handler.wfile.write(b'data: ' + json.dumps(frame).encode() + b'\n\n')
        handler.wfile.write(b'data: [DONE]\n\n')


# ---------------------------------------------------------------------------
# Owned workspace, config and case harness
# ---------------------------------------------------------------------------

def assert_screen_idle_contract():
    """Direct Screen regression, run by each fixture entry point before spawning.

    A drifting shared idle parser must fail here instead of timing out a 30s
    latency/request-count wait: the composer floats at the current terminal
    location, so idle is a cursor-row property, not a physical-bottom property.
    """
    def state(lines, cursor_row, total_rows=8, columns=80, basename='project'):
        screen = Screen(columns, total_rows, basename)
        for index, line in enumerate(lines):
            screen.grid[index][:len(line)] = list(line)
        screen.row = cursor_row
        screen.col = len(lines[cursor_row])
        return screen

    # Floating tail: the composer row is written above the physical bottom.
    idle = 'fixture-model@project> '
    assert state([idle], 0).idle(), 'floating configured composer'
    for basename in ('project B', ' nested D', 'project '):
        assert state([f'fixture-model@{basename}> '], 0, basename=basename).idle(), 'spaces belonging to basename'
    for folder in (':project', '\tproject', 'project', ' project', '@ project', '@project ', '@ project ', '@ '):
        assert not state([f'fixture-model{folder}> '], 0).idle(), 'wrong separator or basename'
    for decoration in (' ', '(—) ', '($1) ', '(—)', '  ', '\t'):
        assert not state([decoration + idle], 0).idle(), 'no badge or leading gap'
    assert state(['> '], 0).idle(), 'floating unconfigured composer'
    assert state(['...@..> '], 0, columns=12).idle(), 'clipped configured composer'
    assert not state(['($1)> '], 0, columns=7).idle(), 'narrow account badge leaked'
    assert state(['Thinking: high', idle], 1).idle(), 'effort confirmation belongs on the footer'
    assert not state(['Thinking: high'], 0).idle()
    for invalid in ('fixture-model@high project> ', 'fixture-model@0.0% project> ',
                    'fixture-model  project  ', 'fixture-model  project > ',
                    'fixture-model@project ',
                    idle + ' ', idle + 'draft  ', 'fixture-model@project! '):
        assert not state([invalid], 0).idle(), invalid
    # Bottom placement keeps working.
    assert state([''] * 7 + [idle], 7).idle(), 'bottom composer'
    # A stale completed prompt above a busy cursor row is not idle.
    assert not state(['> ', 'fixture-model@project⠋ '], 1).idle(), 'stale prompt above busy'
    assert state(['fixture-model@project⠋ '], 0).busy()
    assert not state(['fixture-model  project ⠋ '], 0).busy(), 'retired busy separator'
    # Modal editor lines, approval choices, body rows and drafts never imply idle.
    assert not state(['Search> '], 0).idle(), 'search line'
    assert not state(['Settings> '], 0).idle(), 'settings line'
    assert not state(['Address> '], 0).idle(), 'proxy address line'
    assert not state(['Provider> '], 0).idle(), 'provider line'
    assert not state(['API key> '], 0).idle(), 'secret line'
    assert not state([' Allow once    Deny '], 0).idle(), 'approval choice row'
    assert not state(['rm -rf protected-owned-dir >'], 0).idle(), 'body row ending in >'
    assert not state([idle + 'draft'], 0).idle(), 'filled composer'
    # Real VT bytes: following a split title and a scroll, the caret, not the
    # last nonblank cell, distinguishes one typed space from an empty draft.
    screen = Screen(80, 2)
    for b in ('\x1b]2; nested D\x07\r\n\r\nfixture-model@ nested D⠼ ').encode():
        screen.feed(bytes([b]))
    assert screen.history and screen.busy() and not screen.idle()
    screen.feed('\rfixture-model@ nested D>  \x1b[K'.encode())
    assert not screen.idle()
    screen.feed(b'\x08\x1b[K')
    assert screen.idle()
    task = Screen(40)
    for b in '#5 worker · running'.encode():
        task.feed(bytes([b]))
    assert ''.join(task.grid[0]).rstrip() == '#5 worker · running'
    assert task.col == len('#5 worker · running')
    narrow = Screen(7)
    for b in '(¥2)> '.encode():
        narrow.feed(bytes([b]))
    assert not narrow.idle()
    narrow.feed(b'\r\x1b[K> ')
    assert narrow.idle()


def write_config(home, url, limits=None):
    path = Path(home) / '.thin' / 'config.json'
    path.parent.mkdir(parents=True, exist_ok=True)
    base_limits = {
        'request_timeout_ms': 60000,
        'command_timeout_ms': 10000,
    }
    config = {
        'llm': {'default': 'owned/' + MODEL, 'providers': {'owned': {
            'base_url': url,
            'api_key': KEY,
            'models': {MODEL: {'protocol': 'chat', 'context_tokens': 32768}},
        }}},
        # Per-case overrides stay inside this case's own owned HOME.
        'limits': dict(base_limits, **(limits or {})),
    }
    payload = (json.dumps(config) + '\n').encode()
    path.write_bytes(payload)
    path.chmod(0o600)
    return path, payload


class Workspace:
    def __init__(self, root):
        self.root = Path(root)
        self.home = self.root / 'home'
        self.runtime = self.root / 'runtime'
        self.config_home = self.root / 'config'
        self.cache_home = self.root / 'cache'
        self.state_home = self.root / 'state'
        self.data_home = self.root / 'data'
        self.tmp = self.root / 'tmp'
        self.logs = self.root / 'logs'
        for directory in (self.home, self.runtime, self.config_home, self.cache_home,
                          self.state_home, self.data_home, self.tmp, self.logs):
            directory.mkdir(parents=True, exist_ok=True)
            directory.chmod(0o700)

    def env(self):
        assert str(self.home) != '/root' and Path(self.home).is_dir()
        return {
            'PATH': '/usr/bin:/bin:/usr/local/bin',
            'HOME': str(self.home),
            'XDG_RUNTIME_DIR': str(self.runtime),
            'XDG_CONFIG_HOME': str(self.config_home),
            'XDG_CACHE_HOME': str(self.cache_home),
            'XDG_STATE_HOME': str(self.state_home),
            'XDG_DATA_HOME': str(self.data_home),
            'TMPDIR': str(self.tmp),
            'LANG': 'C.UTF-8',
            'LC_ALL': 'C.UTF-8',
            'TERM': 'xterm-256color',
        }


def bounded_tail(text, lines=DIAG_TAIL_LINES, limit=DIAG_TAIL_CHARS):
    """Bounded, control-free tail of fixture output: never raw ANSI, never unbounded."""
    text = ANSI_TEXT.sub('', text).replace('\r\n', '\n').replace('\r', '')
    text = ''.join(ch for ch in text if ch == '\n' or ch >= ' ')
    rows = [row for row in text.split('\n') if row.strip()][-lines:]
    text = '\n'.join(row[:200] for row in rows)
    return text[-limit:]


def child_log_tail(child, limit=4096):
    """Read the tail of this child's own stdio logs (inside the owned tree only)."""
    chunks = []
    for handle in list(child.logs):
        name = getattr(handle, 'name', None)
        if not isinstance(name, str):
            continue
        try:
            size = os.path.getsize(name)
            with open(name, 'rb') as reader:
                reader.seek(max(0, size - limit))
                chunks.append(reader.read(limit).decode('utf-8', 'replace'))
        except OSError:
            continue
    return '\n'.join(chunks)


class Case:
    def __init__(self, app, base, name):
        self.app = app
        self.name = name
        self.workspace = Workspace(Path(base) / name)
        self.children = []
        self.model = None
        self.daemon = None
        self.state = {}

    def start_model(self, plan, limits=None):
        self.model = ModelFixture(lambda body: plan(self.model, self.state, body))
        url = self.model.start()
        write_config(self.workspace.home, url, limits)
        return url

    def spawn(self, args, cwd, label, pty_mode=True):
        child = Child(self.app, args, cwd, self.workspace.env(), label,
                      log_dir=self.workspace.logs, pty_mode=pty_mode)
        self.children.append(child)
        return child

    def client(self, cwd, label):
        # Only the owned loopback URL has credentials: there is no official
        # metadata source. Any GET to the fixture is still a test failure.
        return self.spawn([], cwd, label, pty_mode=True)

    def assert_sessions(self, expected):
        """Check the public pipe output, not a picker snapshot or the daemon's RPC rows."""
        def footprint():
            return (set(runtime_sockets(self.workspace.runtime)),
                    children_of(self.daemon.proc.pid) if self.daemon else set(),
                    set((self.workspace.home / '.thin/session-index').glob('*/*.json')),
                    self.model.count() if self.model else 0)

        before = footprint()
        result = subprocess.run([self.app, '--sessions'], cwd=self.workspace.root,
                                env=self.workspace.env(), input=b'', capture_output=True,
                                start_new_session=True, timeout=10)
        assert KEY.encode() not in result.stdout + result.stderr, 'listing leaked credential'
        assert result.returncode == 0 and not result.stderr, bounded_tail(result.stderr.decode(errors='replace'))
        text = result.stdout.decode('utf-8')
        if isinstance(expected, str):
            assert text == expected + '\n', repr(text[:512])
        else:
            assert text.endswith('\n'), repr(text[:512])
            header, *rows = text[:-1].split('\n')
            assert header == 'Session ID\tProject\tState\tTitle', repr(text[:512])
            wanted = ['\t'.join((ident, str(project.resolve()), state, title))
                      for ident, project, state, title in expected]
            assert sorted(rows) == sorted(wanted), (rows, wanted)
        assert footprint() == before, '--sessions changed workers, publications or model call count'

    def assert_continue_rejected(self, project, flag, message):
        def footprint():
            return (children_of(self.daemon.proc.pid) if self.daemon else set(),
                    set(runtime_sockets(self.workspace.runtime)), session_files(project),
                    set((self.workspace.home / '.thin/session-index').glob('*/*.json')),
                    self.model.count())

        before = footprint()
        client = self.spawn([flag], project, 'refused-' + flag)
        assert client.wait_exit(client.label, 10) > 0
        client.drain()
        assert message in client.text().splitlines(), annotate(client.text(), client.label)
        assert SYNC_BEGIN not in client.capture and not client.frames(), 'unexpected interactive view'
        client.assert_termios_restored()
        assert footprint() == before, 'refused continue created a worker, checkpoint or request'

    def pick_session(self, client, project, ident, title):
        # Match the visible candidate, not a prompt in scrollback. The final
        # Local time field may be clipped after a long title or folder name. These cases have
        # one target, plus at most the empty current launcher.
        labels = (title + ' ', ident[:8] + ' ')
        folder_field = '  ' + project.resolve().name + '  '

        def target_row():
            for row in client.screen.grid:
                line = ''.join(row).strip()
                if line.removeprefix('> ').startswith(labels) and folder_field in line:
                    return line
            return ''

        def fresh():
            return client.capture.rfind(SYNC_BEGIN) >= mark and client.frame_after(mark)

        mark = client.mark()
        client.send_line('/resume')
        client.pump_until(lambda: fresh() and target_row(),
                          'resume candidate: ' + title, guard=self.model.check)
        if not target_row().startswith('> '):
            mark = client.mark()
            client.send(b'\x1b[B')
            client.pump_until(lambda: fresh() and target_row().startswith('> '),
                              'selected resume candidate: ' + title, guard=self.model.check)
        return target_row

    def resume(self, cwd, project, ident, title, label):
        client = self.client(cwd, label)
        client.pump_until(lambda: client.idle_after(0), 'resume launcher ready', guard=self.model.check)
        self.pick_session(client, project, ident, title)
        mark = client.mark()
        client.send(b'\r')
        return client, mark

    def start_daemon(self, label='daemon'):
        argvs = ['--daemon']
        daemon = self.spawn(argvs, self.workspace.home, label, pty_mode=False)
        self.daemon = daemon
        wait_daemon_socket(self)
        return daemon

    def pump_children(self):
        """Answer what a real terminal would answer (DSR/ACK) while waiting."""
        for child in self.children:
            if child.master is not None:
                child.pump(0.005)

    def wait_prompt(self, prompt, timeout=30):
        return self.model.wait_prompt(prompt, timeout, progress=self.pump_children)

    def release_plan_gates(self):
        for value in self.state.values():
            if isinstance(value, threading.Event):
                value.set()

    def assert_no_secret(self):
        for child in self.children:
            text = child.log_text() if not child.pty_mode else \
                child.text() + (child.screen_text() if child.screen else '')
            assert KEY not in text, '%s leaked the owned credential' % child.label

    def report_failure(self):
        """One bounded JSON line of owned evidence; never raises, never leaks."""
        try:
            children = []
            for child in list(self.children)[:12]:
                try:
                    tail = child.screen.text() if child.pty_mode and child.screen \
                        else child_log_tail(child)
                    children.append({'label': child.label, 'exit': child.proc.poll(),
                                     'tail': bounded_tail(tail)})
                except Exception:  # noqa: BLE001 - one child never hides the rest
                    children.append({'label': getattr(child, 'label', '?'),
                                     'exit': None, 'tail': ''})
            try:
                calls = self.model.count() if self.model is not None else None
            except Exception:  # noqa: BLE001 - keep child evidence anyway
                calls = None
            line = json.dumps({
                'case': self.name,
                'modelCalls': calls,
                'children': children,
            }, ensure_ascii=True, sort_keys=True, separators=(',', ':'))
            line = line.replace(KEY, REDACTED_KEY)
            if len(line) > DIAG_BOUND:
                line = json.dumps({'case': self.name, 'truncated': True,
                                   'children': [item['label'] for item in children]},
                                  ensure_ascii=True, sort_keys=True, separators=(',', ':'))
            print('DIAG daemon case failure: ' + line, file=sys.stderr, flush=True)
        except Exception:  # noqa: BLE001 - diagnostics must not mask the failure
            pass

    def close(self):
        # A case failing inside try/finally reaches close() with the real
        # exception still in flight: snapshot bounded evidence before cleanup.
        if sys.exc_info()[0] is not None:
            self.report_failure()
        self.release_plan_gates()
        for child in reversed(self.children):
            if child is self.daemon and child.proc.poll() is None:
                stop_daemon(self)
                child.close()
                continue
            child.cleanup()
        if self.daemon is not None and self.daemon.proc.poll() is None:
            stop_daemon(self)
            self.daemon.close()
        assert_no_live_endpoint(self, timeout=10)
        self.assert_no_secret()
        if self.model is not None:
            self.model.stop()
            if sys.exc_info()[0] is None:
                self.model.check()  # A late unexpected GET is still a failure.
        assert_private_sessions(self.workspace.home)
        assert_private_runtime(self.workspace.runtime)


# ---------------------------------------------------------------------------
# Process / endpoint / session helpers
# ---------------------------------------------------------------------------

def runtime_sockets(runtime):
    found = []
    root = Path(runtime)
    if not root.is_dir():
        return found
    for directory, _dirs, files in os.walk(str(root)):
        for name in files:
            path = Path(directory) / name
            try:
                info = os.stat(str(path), follow_symlinks=False)
            except OSError:
                continue
            if stmod.S_ISSOCK(info.st_mode):
                found.append(path)
            if len(found) > 64:
                return found
    return found


def endpoint_accepts(path, timeout=0.3):
    probe = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    probe.settimeout(timeout)
    try:
        probe.connect(str(path))
        return True
    except OSError:
        return False
    finally:
        probe.close()


def wait_daemon_socket(case, timeout=25):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if case.daemon.proc.poll() is not None:
            raise AssertionError('daemon exited during startup (code %r): %s' %
                                 (case.daemon.proc.returncode, case.daemon.log_text()[-1200:]))
        if runtime_sockets(case.workspace.runtime) and \
                any(endpoint_accepts(path) for path in runtime_sockets(case.workspace.runtime)):
            return
        time.sleep(0.02)
    raise AssertionError('daemon never published an owned AF_UNIX endpoint under '
                         'XDG_RUNTIME_DIR: %s' % case.daemon.log_text()[-1200:])


def assert_no_live_endpoint(case, timeout=15):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        live = [path for path in runtime_sockets(case.workspace.runtime)
                if endpoint_accepts(path)]
        if not live:
            return
        time.sleep(0.05)
    raise AssertionError('owned endpoint still accepts connections: %r' %
                         [str(path) for path in runtime_sockets(case.workspace.runtime)])


def children_of(pid):
    """Direct+recursive children of one owned PID only (never a system scan)."""
    out, stack, seen = set(), [pid], 0
    while stack:
        current = stack.pop()
        seen += 1
        assert seen <= 512, 'owned child walk bound'
        task_dir = Path('/proc/%d/task' % current)
        if not task_dir.is_dir():
            continue
        for task in task_dir.iterdir():
            children = task / 'children'
            try:
                text = children.read_text()
            except OSError:
                continue
            for field in text.split():
                if not field.isdigit():
                    continue
                child = int(field)
                if child not in out and child != current:
                    out.add(child)
                    stack.append(child)
    return out


def assert_no_tcp_listener(pid):
    """Match LISTEN inodes to this owned process tree, not to host-wide ports."""
    listeners = set()
    for name in ('tcp', 'tcp6'):
        path = Path('/proc/self/net') / name
        if name == 'tcp6' and not path.exists():
            continue  # IPv6 disabled in this kernel.
        with path.open() as rows:
            next(rows)
            for row in rows:
                fields = row.split()
                if fields[3] == '0A':
                    listeners.add('socket:[%s]' % fields[9])
    for owned in children_of(pid) | {pid}:
        for fd in Path('/proc/%d/fd' % owned).iterdir():
            try:
                target = os.readlink(fd)
            except FileNotFoundError:
                continue  # A concurrent close of a non-listener is normal.
            assert target not in listeners, 'owned thin process unexpectedly listening on TCP'


def wait_pids_gone(pids, timeout=20):
    deadline = time.monotonic() + timeout
    pending = set(pids)
    while time.monotonic() < deadline:
        pending = {pid for pid in pending if Path('/proc/%d' % pid).exists()}
        if not pending:
            return
        time.sleep(0.05)
    raise AssertionError('owned child PIDs still alive: %r' % sorted(pending))


def stop_daemon(case, timeout=30):
    daemon = case.daemon
    assert daemon is not None
    if daemon.proc.poll() is not None:
        return daemon.proc.returncode
    kids = children_of(daemon.proc.pid)
    daemon.terminate()
    try:
        code = daemon.proc.wait(timeout=timeout)
    except subprocess.TimeoutExpired:
        daemon.proc.kill()
        daemon.proc.wait(timeout=10)
        raise AssertionError('daemon ignored SIGTERM: %s' % daemon.log_text()[-1200:])
    assert code in (0, -signal.SIGTERM, 128 + signal.SIGTERM), \
        'unexpected daemon SIGTERM exit code %r' % (code,)
    wait_pids_gone(kids, timeout=timeout)
    assert_no_live_endpoint(case, timeout=timeout)
    return code


def session_files(project):
    directory = Path(project) / '.thin' / 'sessions'
    if not directory.is_dir():
        return []
    files = []
    for path in directory.iterdir():
        if SESSION_NAME.match(path.name):
            try:
                if path.is_file():
                    files.append(path)
            except OSError:
                pass
    return sorted(files)


def wait_sessions(project, count=1, timeout=40):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        files = session_files(project)
        if len(files) >= count:
            return files
        time.sleep(0.05)
    raise AssertionError('project %s never published %d session checkpoint(s)' %
                         (project, count))


def session_id(project, count=1):
    path = wait_sessions(project, count)[count - 1]
    match = SESSION_NAME.match(path.name)
    assert match is not None
    return match.group(1)


def checkpoint_contains(project, marker):
    for path in session_files(project):
        try:
            data = path.read_bytes()
        except OSError:
            continue
        if marker.encode() in data:
            return path
    return None


def wait_checkpoint(project, marker, timeout=45):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        path = checkpoint_contains(project, marker)
        if path is not None:
            return path
        time.sleep(0.05)
    raise AssertionError('checkpoint never contained %r' % marker)


def assert_live_project(home, project, ident, owner):
    canonical = str(project.resolve())
    key = hashlib.sha256(os.fsencode(canonical)).hexdigest()[:32]
    index = home / '.thin/session-index'
    path = index / key / (ident + '.json')
    assert list(index.glob('*/' + ident + '.json')) == [path], 'session indexed under wrong project'
    record = json.loads(path.read_bytes())
    assert (record['id'], record['project'], record['project_key'], record['owner']) == (
        ident, canonical, key, owner), 'wrong session owner or project'


def assert_private_sessions(project):
    directory = Path(project) / '.thin' / 'sessions'
    if not directory.is_dir():
        return
    assert stmod.S_IMODE(os.stat(str(directory)).st_mode) & 0o077 == 0, \
        'session directory is not private: %o' % stmod.S_IMODE(os.stat(str(directory)).st_mode)
    for path in directory.iterdir():
        try:
            info = os.stat(str(path), follow_symlinks=False)
        except OSError:
            continue
        if stmod.S_ISREG(info.st_mode):
            mode = stmod.S_IMODE(info.st_mode)
            assert mode & 0o077 == 0, 'session artifact %s is not private: %o' % (path, mode)


def assert_private_runtime(runtime):
    root = Path(runtime)
    for directory, subdirs, files in os.walk(str(root)):
        for name in list(subdirs) + list(files):
            path = Path(directory) / name
            try:
                info = os.stat(str(path), follow_symlinks=False)
            except OSError:
                continue
            if not (stmod.S_ISDIR(info.st_mode) or stmod.S_ISREG(info.st_mode) or
                    stmod.S_ISSOCK(info.st_mode)):
                continue
            mode = stmod.S_IMODE(info.st_mode)
            assert mode & 0o077 == 0, 'runtime artifact %s is not private: %o' % (path, mode)


def service_marker(project):
    return Path(project) / SERVICE_MARKER


def wait_service_ready(project, deadline=15.0):
    marker = service_marker(project)
    until = time.monotonic() + deadline
    while time.monotonic() < until:
        try:
            fields = marker.read_text().split()
        except OSError:
            fields = []
        if len(fields) == 2 and fields[0].isdigit() and fields[1].isdigit():
            pid, port = int(fields[0]), int(fields[1])
            with socket.create_connection(('127.0.0.1', port), timeout=2) as conn:
                conn.sendall(b'GET / HTTP/1.0\r\n\r\n')
                reply = conn.recv(4096)
            assert b'SERVICE-daemon-OK' in reply, 'owned service did not answer'
            assert Path('/proc/%d' % pid).exists(), 'owned service pid disappeared'
            return pid, port
        time.sleep(0.02)
    raise AssertionError('owned background service never bound its loopback port')


def wait_service_gone(pid, port, timeout=20):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if not Path('/proc/%d' % pid).exists():
            try:
                with socket.create_connection(('127.0.0.1', port), timeout=0.5):
                    pass
            except OSError:
                return
        time.sleep(0.05)
    raise AssertionError('owned background service still owns pid %d or port %d' % (pid, port))


def assert_service_gone_now(pid, port, script):
    """No polling: the owner must already have waited for this service.

    A service that is still running (or still bound) at the moment the daemon
    returned proves the owner abandoned the cleanup: the worker that owned this
    service in its own process group was killed instead of being waited for.
    """
    if Path('/proc/%d' % pid).exists():
        assert not owned_service_process(pid, script), \
            'daemon returned while its owned service pid %d was still running' % pid
    try:
        with socket.create_connection(('127.0.0.1', port), timeout=0.5):
            pass
    except OSError:
        return
    raise AssertionError('daemon returned while its owned service still owned port %d' % port)


def owned_service_process(pid, script):
    """Exact ownership proof: this PID still runs the owned workspace script.

    /proc/<pid>/cmdline is matched argv-by-argv against the absolute path of the
    script this fixture wrote into its own workspace, so neither a recycled PID
    nor any unrelated process that merely mentions the file name can match.
    """
    try:
        raw = Path('/proc/%d/cmdline' % pid).read_bytes()
    except OSError:
        return False
    return str(script).encode() in raw.split(b'\x00')


def kill_service_if_alive(pid, script):
    """Cleanup of the one service PID this fixture read from its own marker.

    The PID is not a Popen child of this script, so ownership is proven before
    any signal: a pidfd is opened first and every TERM/KILL travels through that
    fixed descriptor, which the kernel binds to the original process identity
    (no PID-reuse TOCTOU). Only then is /proc/<pid>/cmdline required to carry the
    exact absolute path of this case's owned script. A process that is already
    gone is a silent no-op; a platform without pidfd records that cleanup could
    not be confirmed and never degrades to a bare PID signal. No process table
    scan and no pkill: only this single owned PID is ever considered.
    """
    if not pid:
        return
    opener = getattr(os, 'pidfd_open', None)
    sender = getattr(signal, 'pidfd_send_signal', None)
    if opener is None or sender is None:
        print('NOTE owned service cleanup unconfirmed for pid %d: pidfd unsupported on '
              'this platform; no bare PID signal attempted' % pid, file=sys.stderr)
        return
    try:
        fd = opener(pid, 0)
    except ProcessLookupError:
        return
    except OSError as error:
        print('NOTE owned service cleanup unconfirmed for pid %d: pidfd_open failed (%r); '
              'no bare PID signal attempted' % (pid, error), file=sys.stderr)
        return
    try:
        if not owned_service_process(pid, script):
            return
        for attempt, sig in ((0, signal.SIGTERM), (1, signal.SIGKILL)):
            try:
                sender(fd, sig)
            except ProcessLookupError:
                return
            except OSError as error:
                print('NOTE owned service cleanup unconfirmed for pid %d: pidfd signal '
                      'failed (%r)' % (pid, error), file=sys.stderr)
                return
            deadline = time.monotonic() + 5
            while time.monotonic() < deadline:
                if not Path('/proc/%d' % pid).exists():
                    return
                time.sleep(0.05)
            if attempt:
                print('NOTE owned service pid %d survived SIGKILL' % pid, file=sys.stderr)
    finally:
        os.close(fd)


def annotate(text, label):
    return '%s: %r' % (label, text[-1200:])


def run_conflict(app, workspace, args, label):
    """Retired or conflicting flags must fail parsing, not just require a TTY."""
    completed = subprocess.run([app] + list(args), cwd=str(workspace.home),
                               stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                               stderr=subprocess.PIPE, env=workspace.env(), timeout=15)
    output = completed.stdout + completed.stderr
    assert completed.returncode == 2, '%s was not rejected at parse time' % label
    assert 0 < len(output) <= 8192, '%s diagnostic must be bounded' % label
    text = output.decode('utf-8', 'replace')
    assert 'Usage: thin' in text, annotate(text, label)
    return text


# ---------------------------------------------------------------------------
# Planned replies (each plan asserts the request it is willing to answer)
# ---------------------------------------------------------------------------

def detach_plan(fx, state, body):
    users = real_users(body)
    assert users == [DETACH_PROMPT], 'unexpected request users: %r' % (users,)
    calls, results = tool_history(body)
    assert not calls and not results, 'first turn must not carry tool traffic'
    state['seen'].set()
    assert state['gate'].wait(120), 'gated reply was never released'
    return text_answer(DETACH_ANSWER)


def controller_plan(fx, state, body):
    users = real_users(body)
    calls, results = tool_history(body)
    assert not calls and not results, 'controller proof has no tools'
    if users == ['second-console-probe']:
        return text_answer('second-console-ok')
    if users == [CONTROLLER_PROMPT, 'first-console-probe']:
        assert any(m['role'] == 'assistant' and CONTROLLER_ANSWER in message_text(m)
                   for m in body['messages']), 'first controller lost its previous answer'
        return text_answer('first-console-ok')
    assert users == [CONTROLLER_PROMPT], 'unexpected request users: %r' % (users,)
    state['seen'].set()
    assert state['release'].wait(CONTROLLER_TIMEOUT), 'controller reply was never released'
    return text_answer(CONTROLLER_ANSWER)


def approval_plan(fx, state, body):
    users = real_users(body)
    assert users == [APPROVAL_PROMPT], 'unexpected request users: %r' % (users,)
    calls, results = tool_history(body)
    if not calls:
        return tool_call('approval-tool-1', 'bash',
                         {'command': 'rm -f ' + str(state['victim'])})
    assert len(calls) == 1 and calls[0]['id'] == 'approval-tool-1', 'exactly one approved call'
    assert str(state['victim']) in calls[0]['arguments'], 'approval request changed the command'
    assert results.get('approval-tool-1') is not None, 'approved tool result missing'
    assert not Path(state['victim']).exists(), 'approval did not produce the side effect'
    state['approved'].set()
    return text_answer(APPROVAL_ANSWER)


def service_plan(fx, state, body):
    users = real_users(body)
    assert users == [SERVICE_PROMPT], 'unexpected request users: %r' % (users,)
    calls, results = tool_history(body)
    if not calls:
        return tool_call('svc-1', 'bash',
                         {'command': state['service_cmd'], 'background': True})
    assert len(calls) == 1 and calls[0]['id'] == 'svc-1', 'one background start expected'
    receipt = results.get('svc-1')
    assert receipt is not None, 'background service receipt missing'
    parsed = json.loads(receipt)
    assert isinstance(parsed, dict) and isinstance(parsed.get('id'), str)
    return text_answer(SERVICE_ANSWER)


# ---------------------------------------------------------------------------
# Case 1: no implicit service, no implicit daemon, explicit mode conflicts
# ---------------------------------------------------------------------------

def case_launcher_balance(app, base):
    """A daemon launcher with no worker still owns an account-bound exit snapshot."""
    case = Case(app, base, 'launcher-balance')
    ws = case.workspace
    original_env = ws.env
    ws.env = lambda: dict(original_env(), HTTPS_PROXY='http://127.0.0.1:1', NO_PROXY='')
    store = ws.home / '.thin'
    store.mkdir(mode=0o700)
    key = 'quota-fixture-only'
    try:
        case.start_daemon()
        for provider, base_url, selected, expected, panel in (
                ('deepseek', 'https://api.deepseek.com', 'deepseek-flash', 'Balance: CNY 3.15', 'Balance (CNY): 3.15'),
                ('openai', 'https://api.openai.com/v1', 'gpt-6.2-sol', 'Balance: not available with an OpenAI API key', 'Status: unsupported')):
            if provider == 'deepseek':
                digest = hashlib.sha256(b'thin/quota/v1\0deepseek\0' + key.encode()).hexdigest()
                legacy = store / ('quota-v1-' + digest)
                legacy.mkdir(mode=0o700)
                record = legacy / 'state.json'
                record.write_text(json.dumps({'attempt_ms': int(time.time() * 1000), 'view': {
                    'provider': provider, 'status': 'ready', 'cny': {'len': 4, 'bytes': list(b'3.15'.ljust(32, b'\0'))}}}))
                record.chmod(0o600)
            cfg = store / 'config.json'
            cfg.write_text(json.dumps({'llm': {'default': provider + '/' + selected,
                'providers': {provider: {'base_url': base_url, 'api_key': key}}}}))
            cfg.chmod(0o600)
            project = ws.root / provider
            project.mkdir(mode=0o700)
            view = case.client(project, provider)
            view.pump_until(lambda: view.frame_after(0, selected.encode()), 'configured launcher')
            deadline = time.monotonic() + 8
            while True:
                mark = view.mark()
                view.send_line('/usage')
                view.pump_until(lambda: view.frame_after(mark, b'Session tokens'), 'read usage panel')
                visible = '\n'.join(''.join(row) for row in view.screen.grid)
                known = panel in visible and 'Account: unknown' not in visible
                mark = view.mark()
                view.send(b'\x1b')
                view.pump_until(lambda: view.frame_after(mark) and 'Session tokens' not in '\n'.join(''.join(row) for row in view.screen.grid), 'close usage panel')
                if known:
                    break
                assert time.monotonic() < deadline, 'launcher did not publish selected account'
            mark = view.mark()
            view.send(b'\x04')
            assert view.wait_exit('exit without submitting', 10) == 0
            view.drain()
            # After termios restoration ONLCR can map CRLF to CR CR LF.
            # Verify the final complete rendered line, not the tty's NL encoding.
            assert bytes(view.capture[mark:]).replace(b'\r\r\n', b'\r\n').endswith(b'\r\n\x1b[K\r\n\x1b[K\x1b[38;5;245m' + expected.encode() + b'\x1b[0m\r\n\x1b[K\r\n\x1b[K')
            assert not session_files(project)
            assert not children_of(case.daemon.proc.pid), 'quota display spawned a worker'
        return {'providers': 2, 'workers_created': 0}
    finally:
        case.close()


def case_model_input_errors(app, base):
    """Invalid local options and unavailable models have different causes."""
    case = Case(app, base, 'model-input-errors')
    case.start_model(detach_plan)
    try:
        ws = case.workspace
        config = ws.home / '.thin/config.json'
        before = config.read_bytes()
        case.start_daemon()
        for index, (line, notice) in enumerate((
                ('/model -refresh', 'Usage: /model'),
                ('/model owned/nonexistent', 'Model unavailable'),
        )):
            project = ws.root / ('project-%s' % index)
            project.mkdir(mode=0o700)
            view = case.client(project, 'model-error-%s' % index)
            view.pump_until(lambda: view.idle_after(0, MODEL.encode()), 'initial model', guard=case.model.check)
            mark = view.mark()
            view.send_line(line)
            view.pump_until(lambda: view.frame_after(mark, notice.encode()) and notice in view.screen.text(),
                            'typed model notice', guard=case.model.check)
            assert 'RemoteFailure' not in view.screen.text()
            assert config.read_bytes() == before and case.model.count() == 0
        return {'distinct_notices': 2, 'inference_requests': 0, 'config_unchanged': True}
    finally:
        case.close()


def case_retry_refused_prompt(app, base):
    case = Case(app, base, 'retry-refused')
    project = case.workspace.root / 'project'
    project.mkdir(mode=0o700)
    prompt, answer = 'retry-original-question', 'retry-recovered-answer'

    def plan(body):
        assert real_users(body) == [prompt], 'retry changed or duplicated the user turn'
        return text_answer(answer)

    model = case.model = ModelFixture(plan)
    try:
        write_config(case.workspace.home, model.url)
        case.start_daemon()
        view = case.client(project, 'retry-view')
        view.pump_until(lambda: view.idle_after(0, MODEL.encode()), 'initial model', guard=model.check)
        mark = view.mark()
        assert not model.server.socket.getsockopt(socket.SOL_SOCKET, socket.SO_ACCEPTCONN)
        started = time.monotonic()
        view.send_line(prompt)
        notices = ['Connection retry 1/3 in 1000 ms.', 'Connection retry 2/3 in 3000 ms.', 'Connection retry 3/3 in 5000 ms.']
        for notice in notices:
            view.pump_until(lambda: view.frame_after(mark) and notice in view.screen_text(),
                            notice, guard=model.check)
        # Read the visible grid before typing any slash command. This cannot
        # match the command's echo, an open completion menu, or old scrollback.
        view.pump_until(lambda: view.idle_after(mark) and any('/retry' in ''.join(row) for row in view.screen.grid),
                        'manual retry guidance after exhaustion', guard=model.check)
        assert time.monotonic() - started >= 9, 'retry schedule ended before all three waits elapsed'
        assert model.count() == 0

        model.start()
        mark = view.mark()
        view.send_line('/retry')
        view.pump_until(lambda: view.idle_after(mark) and answer in view.screen_text() and
                        checkpoint_contains(project, answer), 'retry reply committed', guard=model.check)
        mark = view.mark()
        view.send_line('/retry')
        view.pump_until(lambda: view.frame_after(mark) and 'No unsent request to retry.' in view.screen_text(),
                        'completed request cannot be retried', guard=model.check)
        view.send(b'\x04')
        assert view.wait_exit('retry view exit') == 0
        stop_daemon(case)  # No worker can send another POST or change the checkpoint.
        assert model.count() == 1, 'expected exactly one primary inference request'
        saved_path, = session_files(project)
        frame = saved_path.read_bytes()
        assert frame[:9] == b'THINRSM\x00\x03'
        history = json.loads(frame[21 + struct.unpack_from('<I', frame, 9)[0]:])['messages']
        turns = [(m['role'], m['blocks']) for m in history if m['role'] in ('user', 'assistant')]
        assert turns == [
            ('user', [{'text': prompt}]), ('assistant', [{'text': answer}]),
        ], 'expected the original user turn and recovered reply exactly once'
        return {'pre_origin_retry_notices': len(notices), 'primary_requests': 1, 'canonical_turns': 1}
    finally:
        case.close()


def case_no_service(app, base):
    case = Case(app, base, 'case1-no-service')
    case.state.update({'seen': threading.Event(), 'gate': threading.Event()})
    case.state['gate'].set()
    case.start_model(detach_plan)
    try:
        case.assert_sessions('Daemon is not running.')
        assert not any(case.workspace.runtime.iterdir()), 'listing initialized a missing runtime'
        retired = (['--connect'], ['--attach', '0' * 32], ['--takeover'],
                   ['--no-model-auto-refresh'], ['--ssh-listen', '127.0.0.1:0'],
                   ['--daemon', '--ssh-listen', '127.0.0.1:2222'],
                   ['--restore-selection', '0' * 32], ['--help', '--sessions'], ['--version'],
                   ['--print', 'x'], ['--daemon', '--daemon'])
        for args in retired:
            run_conflict(app, case.workspace, args, ' '.join(args))
        master, slave = pty.openpty()
        try:
            for stdin, stdout in [(slave, subprocess.PIPE), (subprocess.DEVNULL, slave)]:
                result = subprocess.run([app], cwd=case.workspace.home, env=case.workspace.env(),
                                        stdin=stdin, stdout=stdout, stderr=subprocess.PIPE, timeout=5)
                assert result.returncode == 1 and not result.stdout
                assert b'stdin and stdout' in result.stderr and b'ssh -tt' in result.stderr
        finally:
            os.close(slave)
            os.close(master)
        assert case.model.count() == 0 and not runtime_sockets(case.workspace.runtime)

        # No daemon: there may be a private worker socket while the view is
        # alive, but not a daemon control socket. An empty visit saves no chat.
        project = case.workspace.root / 'independent-project'
        project.mkdir(mode=0o700)
        control = case.workspace.runtime / 'thin/daemon.sock'
        case.assert_continue_rejected(project, '-c', 'No saved session here. Run thin to start one.')
        default = case.client(project, 'default-foreground')
        default.pump_until(lambda: default.idle_after(0, MODEL.encode()), 'default interactive idle', 30,
                           guard=case.model.check)
        assert not os.path.lexists(control), 'plain thin published a daemon socket'
        default.send(b'\x04')
        code = default.wait_exit('default exit', 25)
        default.drain()
        assert code == 0, 'ordinary thin exit status %r' % (code,)
        assert not runtime_sockets(case.workspace.runtime), 'plain thin left a daemon endpoint'
        assert_no_live_endpoint(case, timeout=3)
        assert not session_files(project) and not session_files(case.workspace.home)
        assert case.model.count() == 0, 'plain thin startup inferred'

        client = case.client(project, 'independent-chat')
        client.pump_until(lambda: client.idle_after(0), 'independent chat ready', guard=case.model.check)
        client.screen.assert_mode('foreground')
        client.send_line(DETACH_PROMPT)
        client.pump_until(lambda: client.idle_after(0, DETACH_ANSWER.encode()),
                          'independent answer', guard=case.model.check)
        client.screen.assert_mode('foreground')
        assert client.screen_text().count(DETACH_PROMPT) == 1 and 'Welcome back' not in client.screen_text()
        ident = wait_checkpoint(project, DETACH_ANSWER).stem
        assert_live_project(case.workspace.home, project, ident, 'foreground')
        assert_no_tcp_listener(client.proc.pid)
        assert not os.path.lexists(control) and not session_files(case.workspace.home)
        case.assert_sessions('Daemon is not running.')  # A live standalone worker is not a daemon.
        client.send(b'\x04')
        assert client.wait_exit('independent chat exit') == 0
        assert not runtime_sockets(case.workspace.runtime)
        assert case.model.count() == 1
        return {'case': 'no-service', 'rejected': len(retired), 'requests': 1}
    finally:
        case.close()


# ---------------------------------------------------------------------------
# Read-only listing and startup against an owned control socket
# ---------------------------------------------------------------------------

def case_sessions_signals(app, base):
    case = Case(app, base, 'sessions-signals')
    control = case.workspace.runtime / 'thin/daemon.sock'
    control.parent.mkdir(mode=0o700)
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as server:
            server.bind(str(control))
            control.chmod(0o600)
            server.listen(1)
            server.settimeout(5)
            for sig in (signal.SIGINT, signal.SIGTERM):
                client = case.spawn(['--sessions'], case.workspace.home, sig.name, pty_mode=False)
                peer, _ = server.accept()
                with peer, peer.makefile('rb') as incoming:
                    peer.settimeout(5)
                    size, = struct.unpack('>I', incoming.read(4))
                    assert 0 < size <= 4096 and json.loads(incoming.read(size))['op'] == 'hello'
                    # Withhold the reply. Default signal termination, not EOF or an RPC timeout.
                    client.proc.send_signal(sig)
                    assert client.wait_exit(sig.name, 3) == -sig
                    assert incoming.read(1) == b''
                assert all(os.fstat(log.fileno()).st_size == 0 for log in client.logs)
        assert not (case.workspace.home / '.thin').exists()
        assert list(control.parent.iterdir()) == [control]
        return {'case': 'sessions-signals', 'signals': ['SIGINT', 'SIGTERM']}
    finally:
        case.close()


def case_wrong_endpoint(app, base):
    case = Case(app, base, 'wrong-endpoint')
    case.start_model(detach_plan)
    home = case.workspace.home
    project = case.workspace.root / 'unopened-project'
    project.mkdir(mode=0o700)
    control = case.workspace.runtime / 'thin/daemon.sock'
    control.parent.mkdir(mode=0o700)

    def rejected(client, expected_error):
        assert client.wait_exit(client.label, 15) > 0, 'invalid endpoint accepted or process crashed'
        client.drain()
        assert expected_error in client.text(), annotate(client.text(), client.label)
        assert not client.frames(), 'fell back to interactive startup'
        client.assert_termios_restored()
        assert not (project / '.thin').exists(), 'started a foreground worker after rejection'
        assert not session_files(home) and not list((home / '.thin/session-index').glob('*/*.json'))
        case.model.check()
        assert case.model.count() == 0

    try:
        control.write_bytes(b'not a socket\n')
        control.chmod(0o600)
        rejected(case.client(project, 'wrong-file'), 'NotASocket')
        assert control.read_bytes() == b'not a socket\n', 'wrong file was replaced'
        control.unlink()

        # A real same-user stream accepts the dial, then closes without a
        # daemon handshake. Losing that peer is not proof of an absent daemon.
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as impostor:
            impostor.bind(str(control))
            control.chmod(0o600)
            impostor.listen(1)
            impostor.settimeout(10)
            # Help must not even connect to a discoverable daemon socket.
            for flag in ('--help', '-h'):
                result = subprocess.run([app, flag], env=case.workspace.env(), cwd=project,
                                        stdin=subprocess.DEVNULL, capture_output=True, timeout=5)
                assert result.returncode == 0 and result.stderr == b''
                assert result.stdout.startswith(b'Usage: thin')
                assert not select.select([impostor], [], [], 0)[0], 'help probed the daemon'
            before = control.stat()
            for kind, diagnostic in [('closed', 'lost communication'),
                                     ('version', 'different protocol versions'),
                                     ('not-daemon', 'did not identify itself as a Thin daemon'),
                                     ('malformed', 'invalid response'),
                                     ('legacy-list', 'this daemon does not support --sessions')]:
                legacy = kind == 'legacy-list'
                client = (case.spawn(['--sessions'], project, kind, pty_mode=False) if legacy
                          else case.client(project, 'wrong-peer-' + kind))
                peer, _ = impostor.accept()
                with peer, peer.makefile('rb') as incoming:
                    peer.settimeout(5)
                    size, = struct.unpack('>I', incoming.read(4))
                    assert 0 < size <= 4096
                    request = json.loads(incoming.read(size))
                    assert request['op'] == 'hello'
                    if kind != 'closed':
                        version = request['v'] + (kind == 'version')
                        payload = (b'{' if kind == 'malformed' else json.dumps({
                            'v': version, 'id': request['id'], 'ok': True,
                            'protocol': version, 'daemon': kind != 'not-daemon',
                        }).encode())
                        peer.sendall(struct.pack('>I', len(payload)) + payload)
                    if legacy:
                        # Valid same-version hello, missing optional capability. EOF, not
                        # an unsupported op (or fallback attach/list), must come next.
                        assert incoming.read(1) == b'', 'sent a command after a legacy hello'
                if legacy:
                    assert client.wait_exit(kind, 10) > 0
                    stdout, stderr = [Path(log.name).read_bytes() for log in client.logs]
                    assert stdout == b'' and diagnostic.encode() in stderr
                    assert case.model.count() == 0 and not (project / '.thin').exists()
                    continue
                rejected(client, diagnostic)
                assert client.text().count('thin: ') == 1
                assert ('different protocol versions' in client.text()) == (kind == 'version')
                if kind == 'closed':
                    assert 'same Thin version' in client.text()
                assert control.is_socket() and os.path.samestat(before, control.stat())
        return {'case': 'wrong-endpoint', 'requests': 0}
    finally:
        case.close()


# Case 2: client hangs up mid-task, worker completes, picker restores result.

def case_detach_continues(app, base):
    case = Case(app, base, 'case2-detach')
    case.state.update({'seen': threading.Event(), 'gate': threading.Event()})
    case.start_model(detach_plan)
    project = case.workspace.root / 'source-project'
    project.mkdir(mode=0o700)
    try:
        case.start_daemon()
        other_cwd = case.workspace.root / 'other-project'
        other_cwd.mkdir(mode=0o700)
        client = case.client(project, 'detach-client')
        client.pump_until(lambda: client.idle_after(0), 'connect launcher idle', 30,
                          guard=case.model.check)
        client.send_line(DETACH_PROMPT)
        case.wait_prompt(DETACH_PROMPT)
        assert case.model.count(DETACH_PROMPT) == 1, 'expected exactly one gated request'
        # Hang up only the frontend while the daemon's POST is still gated.
        client.proc.send_signal(signal.SIGHUP)
        code = client.wait_exit('active frontend hangup', 10)
        assert code == 128 + signal.SIGHUP, 'unexpected frontend hangup status %r' % code
        assert case.model.count(DETACH_PROMPT) == 1
        case.state['gate'].set()
        wait_checkpoint(project, DETACH_ANSWER)
        assert case.model.count(DETACH_PROMPT) == 1, 'daemon replayed or repeated the request'
        assert case.daemon.proc.poll() is None, 'daemon exited with the client'

        ident = session_id(project)
        assert_live_project(case.workspace.home, project, ident, 'daemon')
        assert_no_tcp_listener(case.daemon.proc.pid)
        assert not session_files(case.workspace.home), 'auto-connect saved in HOME instead of cwd'
        workers = children_of(case.daemon.proc.pid)
        assert len(workers) == 1
        case.assert_continue_rejected(other_cwd, '--continue', 'No saved session here. Run thin to start one.')
        alias = case.workspace.root / 'source-alias'
        alias.symlink_to(project, target_is_directory=True)
        warm = case.spawn(['--continue'], alias, 'warm-continue')
        warm.pump_until(lambda: warm.idle_after(0) and DETACH_ANSWER in warm.screen_text(),
                        'continue after frontend hangup', guard=case.model.check)
        assert warm.screen_text().count(DETACH_PROMPT) == 1 and 'Welcome back' not in warm.screen_text()
        assert children_of(case.daemon.proc.pid) == workers
        assert case.model.count() == 1, 'warm continue replayed the turn'
        warm.send(b'\x04')
        assert warm.wait_exit('warm continue exit') == 0
        attached, mark = case.resume(other_cwd, project, ident, DETACH_PROMPT, 'completed-resume')
        attached.pump_until(
            lambda: attached.idle_after(mark, DETACH_ANSWER.encode()),
            'attached completed answer', 40, guard=case.model.check)
        assert case.model.count() == 1, 'attach caused new inference'
        assert DETACH_ANSWER in attached.screen_text(), 'completed answer missing after attach'
        attached.send(b'\x04')
        assert attached.wait_exit('attached exit', 25) == 0
        assert [path.stem for path in session_files(project)] == [ident]
        assert not session_files(other_cwd) and not session_files(case.workspace.home)
        assert_private_sessions(project)
        return {'case': 'detach', 'id': ident, 'requests': case.model.count()}
    finally:
        case.close()


def case_project_cd(app, base):
    # One bare PTY for the whole case, as with a fixed sshd ForceCommand. No
    # shell chdir, reconnect, SSH listener or second launcher can mask routing.
    case = Case(app, base, 'cd')
    home = case.workspace.home
    a, b = case.workspace.root / 'entry-A', case.workspace.root / 'project B'
    server_dirs = [home / ('server ' + name) for name in ('alpha', 'beta', 'gamma')]
    for directory in server_dirs:
        directory.mkdir(mode=0o700)
    c = server_dirs[1] / 'project C'
    (c.parent / 'project A').mkdir(mode=0o700)
    d = c / ' nested D'  # A leading space is part of the directory name.
    projects = (a, b, c, d)
    for project in projects:
        project.mkdir(mode=0o700)
        (project / 'AGENTS.md').write_text('owned-cd-context:' + project.name + '\n')
    (a / 'server local').mkdir(mode=0o700)
    local_dirs = ('local blue', 'local green')
    for name in local_dirs:
        (b / name).mkdir(mode=0o700)
    local_file = 'local blueprint.txt'
    (b / local_file).touch()
    (c / d.name.lstrip()).mkdir()  # Existing decoy if completion loses the leading space.
    (d / 'inside D').mkdir()
    turns = [('seed-a', a, []), ('seed-b', b, []), ('return-a', a, ['seed-a']),
             ('seed-c', c, []), ('fresh-c', c, []), ('seed-d', d, [])]
    gate = case.state['gate'] = threading.Event()
    wire_ids = {}

    def plan(fx, state, body):
        turn, project, previous = turns[fx.count() - 1]
        assert real_users(body) == previous + [turn], 'wrong /cd user history'
        assistants = [message_text(m) for m in body['messages'] if m['role'] == 'assistant']
        assert assistants == [p + '-reply' for p in previous], 'wrong /cd answer history'
        context = '\n'.join(message_text(m) for m in body['messages']
                            if message_text(m).startswith(CONTEXT_PREFIX))
        fields = context.splitlines()
        for field in ('cwd', 'project_root'):
            assert [s for s in fields if s.startswith(field + ': ')] == [f'{field}: {project.resolve()}'], field
        assert {p for p in projects if 'owned-cd-context:' + p.name in context} == {project}
        ids = set(re.findall(r'^session_id: ([0-9a-f]{32})$', context, re.M))
        assert len(ids) == 1, 'missing or ambiguous session identity in actual prompt'
        wire_ids[turn], = ids
        if turn == 'seed-a':
            assert gate.wait(45), 'busy /cd did not leave the original turn running'
        return text_answer(turn + '-reply')

    case.start_model(plan)
    try:
        case.start_daemon()
        client = case.client(a, 'fixed-entry')

        def wait(predicate, label):
            client.pump_until(predicate, label, guard=case.model.check)

        def titled(project):
            title = client.capture.rsplit(b'\x1b]2;', 1)[-1].split(b'\x07', 1)[0]
            return title == os.fsencode(project.name)

        def issue(text):
            mark = client.mark()
            client.send_line(text)
            return mark

        def workers():
            return (children_of(case.daemon.proc.pid), set(runtime_sockets(case.workspace.runtime)),
                    set((home / '.thin/session-index').glob('*/*.json')))

        def confirm_paste(command):
            before, count = workers(), case.model.count()
            mark = client.mark()
            client.send(b'\x1b[200~' + command.encode() + b'\x1b[201~\r')
            wait(lambda: client.frame_after(mark) and draft_is(command), 'paste kept as draft: ' + command)
            assert workers() == before and case.model.count() == count
            mark = client.mark()
            client.send(b'\r')
            return mark

        def query(project, send=issue):
            mark = send('/cd')  # The expected absolute path is NOT in the submitted command.
            wait(lambda: client.idle_after(mark, os.fsencode(project.resolve())) and titled(project),
                 'query canonical cwd ' + project.name)

        def switch(command, project, send=issue):
            n = case.model.count()
            mark = send(command)
            wait(lambda: client.idle_after(mark) and titled(project), 'switch title to ' + project.name)
            assert case.model.count() == n, '/cd sent inference'

        def finish(turn, project, mark):
            answer = turn + '-reply'
            wait(lambda: client.idle_after(mark, answer.encode()), 'answer on selected owner: ' + turn)
            checkpoint = wait_checkpoint(project, answer)
            assert checkpoint.stem == wire_ids[turn]
            assert_live_project(home, project, checkpoint.stem, 'daemon')
            return checkpoint

        def draft_is(text, *, busy=False):
            screen = client.screen
            line = ''.join(screen.grid[screen.row])
            return any(line == (screen.prefix(marker) + text).ljust(screen.columns)
                       for marker in (SPINNERS if busy else ('',)))

        def candidates(present=(), absent=()):
            # Fixture names on visible rows only, never a path typed into the
            # composer or a row in scrollback. No dependence on menu chrome.
            rows = [''.join(row) for i, row in enumerate(client.screen.grid) if i != client.screen.row]
            return (all(any(name in row for row in rows) for name in present) and
                    not any(name in row for name in absent for row in rows))

        def key_frame(data, label, predicate):
            mark = client.mark()
            client.send(data)
            wait(lambda: client.frame_after(mark) and predicate(), label)

        def unchanged(command, notice, *, paste_display=None, consumed=False, busy=False):
            before, count = workers(), case.model.count()
            data = command.encode()
            mark = client.mark()
            shown = command if paste_display is None else paste_display
            client.send(b'\x1b[200~' + data + b'\x1b[201~\r' if paste_display is not None else data)
            wait(lambda: client.frame_after(mark) and draft_is(shown, busy=busy), 'draft ' + repr(command))
            mark = client.mark()
            client.send(b'\r')
            # A same-directory success consumes only its own command. On
            # failure the original draft stays editable, including paste text.
            wait(lambda: client.frame_after(mark, notice) and
                 (client.screen.idle() if consumed else draft_is(shown, busy=busy)),
                 'local /cd disposition: ' + command)
            if not consumed:
                mark = client.mark()
                client.send(b'\x15')
                wait(lambda: client.frame_after(mark) and (client.screen.busy() if busy else client.screen.idle()),
                     'clear rejected draft')
            assert titled(a) and workers() == before and case.model.count() == count, command

        wait(lambda: client.idle_after(0) and titled(a), 'fixed entry A')
        initial_workers = workers()
        query(a)
        assert workers() == initial_workers and case.model.count() == 0
        # Test preservation of an established owner's recall history; lazy
        # creation on first submit has a separate initial-history handoff.
        mark = issue('/new')
        wait(lambda: client.idle_after(mark, b'New session') and titled(a), 'establish A owner')
        assert case.model.count() == 0
        mark = issue('seed-a')
        case.wait_prompt('seed-a')
        wait(lambda: client.frame_after(mark) and client.screen.busy(), 'busy A')
        unchanged('/cd ' + str(b), b'an idle session', busy=True)
        gate.set()
        old_a = finish('seed-a', a, mark)
        # Establish the positive recall control before testing no-op or failed
        # changes. These key events never submit or add a history entry.
        mark = client.mark()
        client.send(b'\x1b[A')
        wait(lambda: client.frame_after(mark) and draft_is('seed-a'), 'baseline A recall')
        mark = client.mark()
        client.send(b'\x1b[B')
        wait(lambda: client.idle_after(mark), 'baseline A draft restored')
        unchanged('/cd    .', os.fsencode(a.resolve()), consumed=True)
        unchanged('/cd missing-target', b'Directory not found')
        # A leading pasted CRLF folds visually; trimming it would silently switch to B.
        unchanged('\r\n/cd ' + str(b), b'Invalid directory path', paste_display='[paste #1 +2 lines]')
        # This pasted path is missing, even though interactive completion has
        # exactly one valid match. A fresh Enter must not choose it implicitly.
        unchanged('/cd    server lo', b'Directory not found', paste_display='/cd    server lo')

        # Actual editor history is still A's. Down restores the exact local
        # draft; neither retained input nor the slash commands became a turn.
        mark = client.mark()
        client.send(b'local-draft\x01\x1b[A')
        wait(lambda: client.frame_after(mark) and draft_is('seed-a'), 'recall original A turn')
        mark = client.mark()
        client.send(b'\x1b[B')
        wait(lambda: client.frame_after(mark) and draft_is('local-draft'), 'restore A draft')
        mark = client.mark()
        client.send(b'\x05\x15')
        wait(lambda: client.idle_after(mark), 'clear unsent draft')
        assert session_files(a) == [old_a] and case.model.count() == 1

        switch('/cd    ' + str(b), b, confirm_paste)
        old_b = finish('seed-b', b, issue('seed-b'))
        before, count = workers(), case.model.count()
        # B is the current project, but the real PTY process started in A.
        key_frame(b'/cd ', 'list B directories', lambda: candidates(local_dirs, [local_file, 'server local']))
        key_frame(b'   ', 'extra separators keep the same B directories',
                  lambda: draft_is('/cd    ') and candidates(local_dirs, [local_file, 'server local']))
        key_frame(b'local bl', 'filter B directories by prefix',
                  lambda: candidates([local_dirs[0]], [local_dirs[1], local_file]))
        key_frame(b'\x1b', 'dismiss directory candidates', lambda: candidates(absent=local_dirs))
        # Esc need not erase the draft to close the menu. Query the actual
        # owner instead of assuming dismissal preserved its working directory.
        if not client.screen.idle():
            key_frame(b'\x15', 'clear dismissed directory draft', client.screen.idle)
        query(b, confirm_paste)
        assert workers() == before and case.model.count() == count
        assert old_b.stem != old_a.stem
        case.pick_session(client, a, old_a.stem, 'seed-a')
        mark = client.mark()
        client.send(b'\r')
        wait(lambda: client.idle_after(mark, b'seed-a-reply') and titled(a), 'resume A history in same PTY')
        assert case.model.count() == 2
        assert finish('return-a', a, issue('return-a')) == old_a

        # From the resumed A owner, browse the server HOME, not entry-A.
        # Sorted siblings make Down, Down, Up select the *middle* branch;
        # neither ignored arrows nor accepting the typed prefix can reach C.
        before, count = workers(), case.model.count()
        key_frame(b'/cd ', 'browse resumed project A', lambda: candidates(['server local']))
        branches = [directory.name for directory in server_dirs]
        key_frame(b'~/server ', 'server HOME prefix', lambda: candidates(branches, ['server local']))
        for key, label in ((b'\x1b[B', 'next'), (b'\x1b[B', 'last'), (b'\x1b[A', 'previous')):
            key_frame(key, label + ' server directory', lambda: candidates(branches))
        leaves = ['project A', c.name]
        key_frame(b'\t', 'expand selected server directory', lambda: candidates(leaves))
        key_frame(b'\x1b[B', 'choose second nested directory', lambda: candidates(leaves))
        assert titled(a) and workers() == before and case.model.count() == count
        key_frame(b'\r', 'enter selected nested project', lambda: client.screen.idle() and titled(c))
        assert case.model.count() == count
        old_c = finish('seed-c', c, issue('seed-c'))
        mark = issue('/new')
        wait(lambda: client.idle_after(mark, b'New session') and titled(c), '/new in selected C')
        new_c = finish('fresh-c', c, issue('fresh-c'))
        # D sorts before its otherwise identical decoy. A Tab must reinsert
        # an explicit relative path, not reinterpret D's space as a separator.
        key_frame(b'/cd   ', 'show leading-space directory', lambda: candidates(['" nested D"']))
        key_frame(b'\t', 'browse leading-space directory',
                  lambda: draft_is('/cd ./ nested D/') and candidates(['inside D']))
        key_frame(b'\r', 'enter browsed directory, not its child or decoy',
                  lambda: client.screen.idle() and titled(d))
        last = finish('seed-d', d, issue('seed-d'))
        paths = [old_a, old_b, old_c, new_c, last]
        assert len({p.stem for p in paths}) == len(paths)
        for project, expected in ((a, [old_a]), (b, [old_b]), (c, [old_c, new_c]), (d, [last]), (home, [])):
            assert set(session_files(project)) == set(expected), 'checkpoint saved in wrong project'
        for turn, _, _ in turns:
            for path in paths:
                assert ((turn + '-reply').encode() in path.read_bytes()) == (wire_ids[turn] == path.stem)
        assert case.model.count() == len(turns)
        client.send(b'\x04')
        assert client.wait_exit('fixed-entry exit', 25) == 0
        return {'case': 'cd', 'sessions': len(paths), 'requests': len(turns)}
    finally:
        case.close()


# ---------------------------------------------------------------------------
# Case 3: controller occupancy; listing/cancel and refusal preserve both views
# ---------------------------------------------------------------------------

def case_controller(app, base):
    case = Case(app, base, 'case4-controller')
    case.state.update({'seen': threading.Event(), 'release': threading.Event()})
    case.start_model(controller_plan)
    project = case.workspace.home
    try:
        case.start_daemon()
        first = case.client(project, 'controller-first')
        first.pump_until(lambda: first.idle_after(0), 'first launcher idle', 30,
                         guard=case.model.check)
        first.screen.assert_mode('daemon')
        busy = first.mark()
        first.send_line(CONTROLLER_PROMPT)
        case.wait_prompt(CONTROLLER_PROMPT)
        # The model receiving the prompt is not the client drawing a busy frame:
        # wait for the spinner on the new frame's actual empty composer.
        first.pump_until(lambda: first.frame_after(busy) and first.screen.busy(),
                         'controller busy frame', 30, guard=case.model.check)
        ident = session_id(project)

        case.assert_continue_rejected(project, '-c', 'Session is already in use.')

        # The gated task has an empty but busy composer: Ctrl-D must not
        # detach or cancel it. The picker interaction proves it is still live.
        first.send(b'\x04')
        row = case.pick_session(first, project, ident, CONTROLLER_PROMPT)
        esc_mark = first.mark()
        first.send(b'\x1b')
        first.pump_until(lambda: first.frame_after(esc_mark) and not row(),
                         'Esc closed picker on running task', guard=case.model.check)
        assert not first.screen.idle(), 'Esc stopped the pending task'

        other = case.workspace.root / 'second-project'
        other.mkdir(mode=0o700)
        second, mark = case.resume(other, project, ident, CONTROLLER_PROMPT, 'controller-second')
        second.pump_until(lambda: second.idle_after(mark, b'Session open in another terminal. Use it there or disconnect it before /resume.'),
                          'occupied session identifies the other terminal', 20, guard=case.model.check)
        assert case.model.count() == 1, 'listing, Esc or refused resume issued inference'

        # The refused launcher still controls its own project, not the occupied
        # session. A second writer or a hidden fork of its history fails here.
        second.send_line('second-console-probe')
        second.pump_until(lambda: second.idle_after(mark, b'second-console-ok'),
                          'refused launcher still usable', guard=case.model.check)
        other_id = wait_checkpoint(other, 'second-console-ok').stem
        assert other_id != ident
        case.assert_sessions([(ident, project, 'running', CONTROLLER_PROMPT),
                              (other_id, other, 'idle', 'second-console-probe')])
        assert case.model.count() == 2 and case.daemon.proc.poll() is None

        case.state['release'].set()
        first.pump_until(lambda: first.idle_after(busy, CONTROLLER_ANSWER.encode()),
                         'original task completed on first console', guard=case.model.check)
        first.screen.assert_mode('daemon')
        assert b'Stop and clear' not in first.capture[esc_mark:], 'picker Esc opened the stop dialog'
        assert wait_checkpoint(project, CONTROLLER_ANSWER).stem == ident
        first.send_line('first-console-probe')
        first.pump_until(lambda: first.idle_after(busy, b'first-console-ok'),
                         'original controller still writable', guard=case.model.check)
        assert wait_checkpoint(project, 'first-console-ok').stem == ident
        assert case.model.count() == 3, 'extra inference after refused switch'
        for client in (second, first):
            client.send(b'\x04')
            assert client.wait_exit('controller exit', 25) == 0
        return {'case': 'controller', 'id': ident, 'requests': case.model.count()}
    finally:
        case.close()


# ---------------------------------------------------------------------------
# Offline approval survives frontend loss
# ---------------------------------------------------------------------------

def case_offline_approval(app, base):
    case = Case(app, base, 'case6-approval')
    case.state.update({'approved': threading.Event(), 'victim': None})
    project = case.workspace.home
    victim = project / '.ssh' / 'fixture-marker'
    victim.parent.mkdir(parents=True)
    victim.write_text('owned\n')
    case.state['victim'] = victim
    case.start_model(approval_plan)
    try:
        case.start_daemon()
        client = case.client(project, 'approval-client')
        client.pump_until(lambda: client.idle_after(0), 'approval launcher idle', 30,
                          guard=case.model.check)
        client.send_line(APPROVAL_PROMPT)
        client.pump_until(lambda: client.frame_after(0, b'Allow once'), 'approval popup', 40,
                          guard=case.model.check)
        assert victim.exists(), 'dangerous command ran before any approval'
        ident = session_id(project)

        # No client connected: the approval must stay pending, never self-grant.
        client.kill()
        assert client.wait(10) == -signal.SIGKILL
        time.sleep(2.5)
        assert victim.is_file() and victim.read_text() == 'owned\n', \
            'offline approval was auto-granted'
        assert case.model.count(APPROVAL_PROMPT) == 1, 'offline approval continued inference'
        case.assert_sessions([(ident, project, 'waiting for approval', APPROVAL_PROMPT)])
        # Stop only the owned worker (the command is still awaiting approval).
        # It remains managed but cannot answer a live status query. A pidfd
        # also ensures the finally block cannot signal a reused PID.
        worker, = children_of(case.daemon.proc.pid)
        fd = os.pidfd_open(worker)
        try:
            signal.pidfd_send_signal(fd, signal.SIGSTOP)
            try:
                case.assert_sessions([(ident, project, 'unknown', '-')])
            finally:
                signal.pidfd_send_signal(fd, signal.SIGCONT)
        finally:
            os.close(fd)

        attached, mark = case.resume(project, project, ident, APPROVAL_PROMPT, 'approval-resume')
        deadline = time.monotonic() + 40

        def approval_guard():
            case.model.check()
            assert victim.is_file() and victim.read_text() == 'owned\n', 'pending approval executed'
            assert case.model.count(APPROVAL_PROMPT) == 1, 'popup caused inference'

        attached.pump_until(
            lambda: attached.frame_after(mark, b'Allow once') and
            b'Allow once' in attached.capture and b'Deny' in attached.capture,
            'full approval popup frame', max(0, deadline - time.monotonic()), guard=approval_guard)
        tokens = set()
        for page in range(9):  # Initial frame plus at most eight PageDown ACKs.
            approval_guard()
            rows = [''.join(row) for row in attached.screen.grid]
            questions = [i for i, row in enumerate(rows)
                         if 'Allow once' in row and 'Deny' in row]
            assert len(questions) == 1, 'missing or changed default-allow approval'
            row = questions[0]
            assert row >= 3, 'approval preview outside screen'
            # This fixture's command fills the compact preview; these three
            # adjacent rows contain only preview and any modal hint.
            preview = '\n'.join(rows[row - 3:row])
            tokens.update(token for token in ('rm -f ', '.ssh/fixture-marker') if token in preview)
            if len(tokens) == 2:
                break
            if page == 8:
                break
            before = attached.mark()
            attached.send(b'\x1b[6~')
            attached.pump_until(lambda: attached.frame_after(before, b'Allow once'),
                                'approval preview page acknowledged',
                                max(0, deadline - time.monotonic()), guard=approval_guard)
        assert len(tokens) == 2, 'approval preview lost the command'

        # Allow is already the default. An unrelated repaint of that default
        # is not proof that the reattached client processed a navigation key.
        for key, selected in ((b'\x1b[B', b'\x1b[7m Deny '),
                              (b'\x1b[A', b'\x1b[30;48;5;208m Allow once ')):
            before = attached.mark()
            attached.send(key)
            attached.pump_until(lambda: attached.frame_after(before, selected),
                                'changed approval selection acknowledged', 25,
                                guard=approval_guard)
        attached.send(b'\r')
        attached.pump_until(lambda: attached.idle_after(0, APPROVAL_ANSWER.encode()),
                            'approved completion', 40, guard=case.model.check)
        assert not victim.exists(), 'approved command did not remove the owned fixture'
        assert case.model.count(APPROVAL_PROMPT) == 2, 'approved round count'
        body = case.model.snapshot()[-1]
        calls, results = tool_history(body)
        assert len(calls) == 1 and calls[0]['id'] == 'approval-tool-1', 'duplicate execution'
        assert results.get('approval-tool-1') is not None
        attached.send(b'\x04')
        assert attached.wait_exit('approval exit', 25) == 0
        return {'case': 'approval', 'id': ident, 'requests': case.model.count()}
    finally:
        case.close()


# ---------------------------------------------------------------------------
# Case 7: daemon SIGTERM reclaims workers and owned background services
# ---------------------------------------------------------------------------

def case_daemon_reclaim(app, base):
    case = Case(app, base, 'case7-reclaim')
    project = case.workspace.home
    script = project / SERVICE_SCRIPT
    script.write_text(SERVICE_SOURCE)
    # Absolute owned path: the cmdline ownership check matches this exactly.
    case.state['service_cmd'] = 'exec python3 -u %s %s daemon' % (
        shlex.quote(str(script)), SERVICE_MARKER)
    case.start_model(service_plan)
    service_pid = None
    # Same real discovery index and model config; only the runtime differs.
    other = Case(app, base, 'other-daemon')
    other.workspace.home = case.workspace.home
    try:
        daemon = case.start_daemon()
        client = case.client(project, 'reclaim-client')
        client.pump_until(lambda: client.idle_after(0), 'reclaim launcher idle', 30,
                          guard=case.model.check)
        client.send_line(SERVICE_PROMPT)
        client.pump_until(lambda: client.idle_after(0, SERVICE_ANSWER.encode()),
                          'service start answer', 40, guard=case.model.check)
        assert client.screen_text().count(SERVICE_PROMPT) == 1 and 'Welcome back' not in client.screen_text()
        service_pid, service_port = wait_service_ready(project)
        assert case.model.count(SERVICE_PROMPT) == 2
        client.send(b'\x04')
        assert client.wait_exit('reclaim client exit', 25) == 0

        ident = wait_checkpoint(project, SERVICE_ANSWER).stem
        assert_live_project(case.workspace.home, project, ident, 'daemon')
        other.start_daemon()
        other.assert_sessions('No managed sessions.')  # The original still owns a live, detached worker.
        observer = other.client(project, 'foreign-runtime-picker')
        observer.pump_until(lambda: observer.idle_after(0), 'foreign launcher ready')
        mark = observer.mark(); observer.send_line('/resume')
        def foreign_badge():
            return observer.frame_after(mark) and any(SERVICE_PROMPT + '  Unknown' in ''.join(row) for row in observer.screen.grid)
        observer.pump_until(foreign_badge, 'foreign live owner shown as unknown, not inactive')
        mark = observer.mark(); observer.send(b'\x04')
        observer.pump_until(lambda: observer.idle_after(mark) and all(SERVICE_PROMPT not in ''.join(row) for row in observer.screen.grid), 'dismissed foreign picker')
        observer.send(b'\x04'); assert observer.wait_exit('foreign observer exit', 10) == 0
        case.assert_sessions([(ident, project, 'idle', SERVICE_PROMPT)])
        workers = children_of(daemon.proc.pid)
        completed_marker = project / (SERVICE_MARKER + '.completed')
        assert not completed_marker.exists(), 'service completed before shutdown'
        stopping_ns = time.monotonic_ns()
        code = stop_daemon(case)
        returned_ns = time.monotonic_ns()
        shutdown_seconds = round((returned_ns - stopping_ns) / 1e9, 3)
        # The handler writes only after its actual cooperative cleanup. Requiring
        # the marker and dead service immediately on return rejects early KILL
        # or daemon exit without waiting for the owned service.
        assert_service_gone_now(service_pid, service_port, script)
        assert completed_marker.exists(), 'daemon returned before service cleanup completed'
        marker_pid, started_ns, completed_ns = map(int, completed_marker.read_text().split())
        assert marker_pid == service_pid, 'completion marker belongs to another process'
        assert stopping_ns <= started_ns <= completed_ns <= returned_ns, 'invalid service cleanup timing'
        assert completed_ns - started_ns >= int((SERVICE_STOP_DELAY - 0.05) * 1e9), \
            'service cleanup did not run for its configured delay'
        wait_service_gone(service_pid, service_port)
        service_pid = None
        assert checkpoint_contains(project, SERVICE_ANSWER).stem == ident
        assert_live_project(case.workspace.home, project, ident, 'daemon')
        other.assert_sessions('No managed sessions.')  # Same project/ID now survives only as history.
        assert case.model.count() == 2, 'listing or SIGTERM injected inference'
        assert no_pid_resignal(daemon.proc.pid), 'stale daemon PID was signalled again'
        return {'case': 'reclaim', 'daemonExit': code, 'workersDiscovered': sorted(workers),
                'servicePortClosed': service_port, 'shutdownSeconds': shutdown_seconds}
    finally:
        try:
            if service_pid is not None:
                kill_service_if_alive(service_pid, script)
            case.close()
        finally:
            other.close()


def no_pid_resignal(pid):
    """Ownership rule check: a reaped daemon PID is never signalled by teardown."""
    return not Path('/proc/%d' % pid).exists()


# ---------------------------------------------------------------------------

def stream_measurement(samples, count, daemon):
    assert len(samples) == count and count > 0, 'incomplete stream latency samples'
    ordered = sorted(samples)
    p95 = ordered[(count * 95 - 1) // 100]
    return {'mode': 'daemon' if daemon else 'foreground',
            'p50_ms': round(ordered[count // 2], 3), 'p95_ms': round(p95, 3),
            'max_ms': round(ordered[-1], 3), 'samples': count,
            'target_ms': 30, 'target_met': p95 <= 30,
            'scope': 'SSE send-start to owned PTY observed sequence coverage'}


def check_stream_sequence(screen, count):
    # Screen.text() inserts a newline between physical rows. Ignore that
    # boundary, but do not repair broken markers by deleting visible spaces.
    markers = re.findall(r'K([0-9]{4})(?![0-9])', screen.replace('\n', ''))
    assert markers == ['%04d' % i for i in range(count)], 'stream markers missing, duplicated or out of order'


def case_streaming(app, base, daemon=False):
    """A fast SSE must stay incremental while its terminal event is withheld."""
    case = Case(app, base, 'stream-daemon' if daemon else 'stream-foreground')
    release = threading.Event()
    case.state['stream_release'] = release
    sent = []
    count = 1600

    class StreamFixture(ModelFixture):
        def emit(self, handler, value):
            handler.send_response(200)
            handler.send_header('Content-Type', 'text/event-stream')
            handler.send_header('Connection', 'close')
            handler.close_connection = True
            handler.end_headers()
            for index in range(count):
                frame = {'choices': [{'index': 0, 'delta': {'content': 'K%04d ' % index},
                                       'finish_reason': None}]}
                # One monotonic clock covers send-start and PTY observation.
                # Record before flush so an immediately visible byte cannot
                # race ahead of its timestamp in the fixture thread.
                sent.append(time.monotonic())
                handler.wfile.write(b'data: ' + json.dumps(frame).encode() + b'\n\n')
                handler.wfile.flush()
                if release.wait(0.002):
                    return
            assert release.wait(20), 'frontend did not display the stream before completion'
            frame = {'choices': [{'index': 0, 'delta': {}, 'finish_reason': 'stop'}],
                     'usage': {'prompt_tokens': 120, 'completion_tokens': count,
                               'total_tokens': 120 + count}}
            handler.wfile.write(b'data: ' + json.dumps(frame).encode() + b'\n\ndata: [DONE]\n\n')
            handler.wfile.flush()

    try:
        case.model = StreamFixture(lambda body: text_answer('unused'))
        write_config(case.workspace.home, case.model.start())
        project = case.workspace.home
        if daemon:
            case.start_daemon()
        client = case.client(project, 'stream-view')
        client.pump_until(lambda: client.idle_after(0), 'stream initial idle', 25,
                          guard=case.model.check)
        mark = client.mark()
        client.send_line('Stream the owned sequence without tool calls.')
        deadline = time.monotonic() + 15
        latest = -1
        maximum_lag = 0
        updates = 0
        visible_latency_ms = []
        while time.monotonic() < deadline:
            client.pump(0.002)
            case.model.check()
            visible = [int(value) for value in re.findall(r'K(\d{4})', client.screen_text())]
            current = max(visible, default=-1)
            if current > latest:
                observed = time.monotonic()
                # Every newly covered sequence position gets the observation
                # time, not just the freshest chunk (which hides repaint waits).
                visible_latency_ms.extend((observed - sent[index]) * 1000
                                          for index in range(latest + 1, current + 1))
                updates += 1
                latest = current
            # Enough room for scheduling jitter and a complete terminal frame,
            # but not for the 1024-event eviction/history-replay catch-up path.
            lag = len(sent) - 1 - latest
            maximum_lag = max(maximum_lag, lag)
            assert lag <= 256, 'stream display fell behind by %d events' % lag
            if latest == count - 1:
                break
        assert latest == count - 1, 'stream tail not visible while final event is gated'
        assert updates >= 8, 'stream collapsed into a final bulk repaint'
        check_stream_sequence(client.screen_text(), count)
        latency = stream_measurement(visible_latency_ms, count, daemon)
        print('STREAM_LATENCY ' + json.dumps(latency), flush=True)
        assert not release.is_set(), 'completion gate opened before incremental visibility'
        release.set()
        client.pump_until(lambda: client.idle_after(mark, b'K1599'), 'stream final idle', 20,
                          guard=case.model.check)
        assert case.model.count() == 1, 'stream recovery repeated inference'
        client.send(b'\x04')
        assert client.wait_exit('stream frontend exit', 20) == 0
        return {'case': 'stream-daemon' if daemon else 'stream-foreground',
                'requests': 1, 'chunks': len(sent), 'visible_updates': updates,
                'max_pending_chunks': maximum_lag, 'tail_before_finish': True,
                'visibility_latency': latency}
    finally:
        release.set()
        case.close()


def compare_stream(paths):
    # Pin the exact executables being reported: a rebuild at either original
    # path must not switch binaries halfway through an A/B/B/A series.
    with tempfile.TemporaryDirectory(prefix='thin-stream-binaries-') as directory:
        apps = {}
        for label, path in zip('AB', paths):
            source = Path(path).resolve(strict=True)
            if not source.is_file() or not os.access(source, os.X_OK):
                raise SystemExit(f'{label}: expected an executable file')
            snapshot = Path(directory) / label
            digest = hashlib.sha256()
            with source.open('rb') as src, snapshot.open('xb') as dst:
                while chunk := src.read(1024 * 1024):
                    dst.write(chunk)
                    digest.update(chunk)
            snapshot.chmod(0o500)
            apps[label] = str(snapshot)
            print(f'{label}: sha256={digest.hexdigest()}', flush=True)
        for daemon in (False, True):
            measurements = []
            for i, label in enumerate('ABBA', 1):
                print(f'run {i}/4: {label}', flush=True)
                with tempfile.TemporaryDirectory(prefix='thin-stream-compare-') as base:
                    result = case_streaming(apps[label], Path(base), daemon=daemon)
                measurements.append(result['visibility_latency']['p95_ms'])
            a1, b1, b2, a2 = measurements
            print('STREAM_COMPARE ' + json.dumps({'mode': result['visibility_latency']['mode'], 'order': 'ABBA',
                  'p95_ms': measurements, 'paired_B_minus_A_ms': [round(b1-a1, 3), round(b2-a2, 3)]}), flush=True)


def main():
    if not __debug__:
        raise SystemExit('test assertions must be enabled; unset PYTHONOPTIMIZE and do not use -O')
    if sys.platform == 'linux' and len(sys.argv) == 4 and sys.argv[1] == '--compare-stream':
        return compare_stream(sys.argv[2:])
    cd_only = len(sys.argv) == 3 and sys.argv[1] == '--cd'
    if (len(sys.argv) != 2 and not cd_only) or sys.platform != 'linux':
        raise SystemExit('Linux usage: daemon_mock.py [--cd] THIN | daemon_mock.py --compare-stream OLD_THIN NEW_THIN')
    app = str(Path(sys.argv[-1]).resolve(strict=True))
    assert_screen_idle_contract()
    assert_title_contract(Screen)
    results = []
    with tempfile.TemporaryDirectory(prefix='thin-daemon-owned-') as base:
        root = Path(base)
        root.chmod(0o700)
        cases = (
            ('no service and mode conflicts', case_no_service),
            ('initial account snapshot without a worker', case_launcher_balance),
            ('model syntax versus unavailable selection', case_model_input_errors),
            ('refused prompt recovers through /retry', case_retry_refused_prompt),
            ('wrong endpoint fails closed', case_wrong_endpoint),
            ('noninteractive listing interrupted before hello reply', case_sessions_signals),
            ('daemon auto-connect and resume completion', case_detach_continues),
            ('fixed-entry /cd project routing', case_project_cd),
            ('busy picker Esc and controller refusal', case_controller),
            ('offline dangerous approval', case_offline_approval),
            ('daemon SIGTERM reclaim', case_daemon_reclaim),
            ('foreground incremental stream', case_streaming),
            ('daemon incremental stream', lambda app, root: case_streaming(app, root, daemon=True)),
        )
        for label, run_case in cases:
            if cd_only and run_case is not case_project_cd:
                continue
            evidence = run_case(app, root)
            results.append(evidence)
            print('PASS daemon %s: %s' % (label, json.dumps(evidence)))
        (root / 'evidence.json').write_text(json.dumps({'cases': results}, indent=2) + '\n')
    if cd_only:
        return
    print('PASS test-daemon: owned daemon, PTY resume without takeover, offline approval, '
          'SIGTERM reclaim; no real API, no real SSH port')


if __name__ == '__main__':
    main()
