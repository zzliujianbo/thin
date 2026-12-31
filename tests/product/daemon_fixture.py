"""Shared, isolated PTY, loopback model and process fixtures for daemon acceptance tests."""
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
import signal
import socket
import stat as stmod
import struct
import subprocess
import sys
import termios
import threading
import time

from composer_fixture import with_context, SPINNERS, empty_at, prefix
from pty_title import title_basename, title_end
from suggestion_fixture import Suggestions

ACK = b'\x1b[?25h'
SYNC_BEGIN = b'\x1b[?2026h'
FRAME_END = b'\x1b[?2026l' + ACK
CSI = re.compile(rb'\x1b\[([0-9;?]*)([@-~])')
ASCII_RUN = re.compile(rb'[ -~]+')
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
        self.window_title = None
        self.bells = 0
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
                        self.window_title = data[i + 4:end - 1].decode()
                        self.basename = title_basename(self.window_title)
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
                if final in (b'h', b'l') and args.startswith(b'?'):
                    modes = set(args[1:].split(b';'))
                    assert modes.isdisjoint({b'1049', b'1047', b'47'}), 'alternate screen'
                    assert modes.isdisjoint({b'1000', b'1002', b'1003', b'1006'}), 'terminal mouse takeover'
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
            if 32 <= b < 127:
                # Copy a printable span one physical row at a time. Keep
                # the final wrap pending across reads and SGR changes.
                end = ASCII_RUN.match(data, i).end()
                while i < end:
                    if self.wrap_pending:
                        self.down()
                        self.col = 0
                    n = min(end - i, self.columns - self.col)
                    self.grid[self.row][self.col:self.col + n] = data[i:i + n].decode('ascii')
                    i += n
                    self.col += n
                    self.wrap_pending = self.col == self.columns
                    if self.wrap_pending:
                        self.col -= 1
                continue
            glyph = chr(b)
            if b == 0xe2:
                if len(data) - i < 3:
                    break
                token = data[i:i + 3]
                if token in ('—'.encode(), '…'.encode(), '•'.encode(), '◦'.encode(), '–'.encode(), '✓'.encode(), '●'.encode(), 'Ⅱ'.encode(), '○'.encode(), '✗'.encode(), '↳'.encode()) or (token[1] == 0xa0 and 0x80 <= token[2] <= 0xbf):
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
            if b == 7:  # Bare BEL only. The title terminator was consumed by title_end.
                self.bells += 1
            elif b == 13:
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

    def visible_rows(self):
        return self.history[-400:] + [''.join(row) for row in self.grid]

    def text(self):
        return '\n'.join(self.visible_rows())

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
        return with_context(prefix(self.columns, self.basename, marker=marker), ''.join(self.grid[self.row]))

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
        self.stream_probe = None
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
        if data and self.stream_probe is not None:
            self.stream_probe.last_read = time.monotonic_ns()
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
        self.quick_reply = None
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
            if self.quick_reply and self.quick_reply(handler, body):
                return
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
    idle = 'fixture-model@project:--%> '
    for field in (':0%', ':9%', ':10%', ':99%', ':100%'):
        assert state([f'fixture-model@project{field}> '], 0).idle()
    for field in ('', ' 0%', ':0% ', ':--% ', ':101%', ':00%', ' :1%', ': 1%', ':1.0%', ':?%'):
        assert not state([f'fixture-model@project{field}> '], 0).idle()
    assert state([idle], 0).idle(), 'floating configured composer'
    for basename in ('project B', ' nested D', 'project '):
        assert state([f'fixture-model@{basename}:--%> '], 0, basename=basename).idle(), 'spaces belonging to basename'
    for folder in (':project', '\tproject', 'project', ' project', '@ project', '@project ', '@ project ', '@ '):
        assert not state([f'fixture-model{folder}:--%> '], 0).idle(), 'wrong separator or basename'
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
                    idle + ' ', idle + 'draft  ', 'fixture-model@project:--% ! '):
        assert not state([invalid], 0).idle(), invalid
    # Bottom placement keeps working.
    assert state([''] * 7 + [idle], 7).idle(), 'bottom composer'
    # A stale completed prompt above a busy cursor row is not idle.
    assert not state(['> ', 'fixture-model@project:42% ⠋ '], 1).idle(), 'stale prompt above busy'
    assert state(['fixture-model@project:42% ⠋ '], 0).busy()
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
    for b in ('\x1b]2; nested D\x07\r\n\r\nfixture-model@ nested D:55% ⠼ ').encode():
        screen.feed(bytes([b]))
    assert screen.history and screen.busy() and not screen.idle()
    for b in '\x1b]2;⠼  nested D\x07'.encode():
        screen.feed(bytes([b]))
    assert screen.busy() and screen.bells == 0
    screen.feed('\rfixture-model@ nested D:55%>  \x1b[K'.encode())
    assert not screen.idle()
    screen.feed(b'\x08\x1b[K')
    assert screen.idle()
    task = Screen(40)
    for b in '#5 worker · running'.encode():
        task.feed(bytes([b]))
    assert ''.join(task.grid[0]).rstrip() == '#5 worker · running'
    assert task.col == len('#5 worker · running')
    for b in '\r\n· • ◦ ✓ ✗ – … ● ○'.encode():
        task.feed(bytes([b]))
    assert ''.join(task.grid[1]).rstrip() == '· • ◦ ✓ ✗ – … ● ○'
    assert task.col == len('· • ◦ ✓ ✗ – … ● ○')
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
        env = self.workspace.env()
        if self.state.get('stream_probe'):
            env['THIN_STREAM_PROBE_DIR'] = str(self.workspace.logs)
        child = Child(self.app, args, cwd, env, label,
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
        # A foreground worker may already be listening in this runtime.
        if endpoint_accepts(case.workspace.runtime / 'thin' / 'daemon.sock'):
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
