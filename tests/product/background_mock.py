#!/usr/bin/env python3
"""Owned-loopback acceptance for instance-owned background services.

Build interface: python3 tests/product/background_mock.py /absolute/path/thin

Everything is an owned fixture: a temporary HOME/project, a literal 127.0.0.1
chat server, an inline fake key, an owned `python3 -u` service per job, and
bounded process groups. No real API, no user configuration, no installs.

One foreground PTY, four user turns. The service started in turn 1 must
still answer on its socket after that task finished; turn 2 manages it
(status/logs/stop). Turn 3 lets a job exit naturally during a gated SSE reply;
it must disappear without a completion notice before the tail arrives.
Turn 4 displays six independently identifiable live commands in launch order.
With an unsent draft in the editor, it checks list/logs, stops a middle job,
checks its status, repeats the stop and queries an unknown id. Five siblings
must still answer before Ctrl-D. Between turns, local /jobs panels must show
only running jobs, with no model calls. All six PIDs and sockets must be gone after
foreground exit, before the fixture withdraws their lease.

This checks answers on a settled terminal frame, not the former headless
stdout/stderr separation, escape-free stdout or automatic one-shot exit.

No fixed concurrency limit is asserted anywhere: six services are alive at the
same time because all six really run, not because a counter allowed them.
"""
import contextlib
import errno
import fcntl
import http.server
import json
import os
from pathlib import Path
import pty
import re
import select
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import termios
import threading
import time

from pty_title import assert_title_contract, title_end
from composer_fixture import with_context, SPINNERS, empty_at, prefix
from suggestion_fixture import Suggestions

ACK = b'\x1b[?25h'
# A complete frame releases synchronized display and then shows the cursor
# (src/ui/terminal.zig); exit and resize-recovery bytes reuse the bare
# cursor-show, so frame completion needs the release marker as well.
SYNC_BEGIN = b'\x1b[?2026h'
FRAME_END = b'\x1b[?2026l' + ACK
CSI = re.compile(rb'\x1b\[([0-9;?]*)([@-~])')

# Only the complete cursor-row composer decoration implies idle.
SCREEN_GLYPHS = {c.encode(): c for c in SPINNERS + '●○•◦–✓✗—…·│'}
STATUS = '[•◦' + SPINNERS + ']'
ELAPSED = r'(?:\d+s|\d+m[0-5]\ds)'
ACTIVE_ROW = re.compile(r'^background: ' + STATUS + r'(?: |$)')


class Screen:
    """Bounded VT subset used to read the real composer/footer state."""

    def __init__(self, columns):
        self.columns = columns
        self.grid = [[' '] * columns for _ in range(24)]
        self.history = []
        self.row = self.col = 0
        self.pending = b''

    def down(self):
        if self.row == 23:
            self.history.append(''.join(self.grid.pop(0)))
            assert len(self.history) < 2048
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
                assert not (final in (b'h', b'l') and any(x in args.split(b';') for x in (b'?1049', b'?1047', b'?47')))
                n = int(args) if args.isdigit() else 1
                if final == b'A': self.row = max(0, self.row - n)
                elif final == b'B': self.row = min(23, self.row + n)
                elif final == b'C': self.col = min(self.columns - 1, self.col + n)
                elif final == b'D': self.col = max(0, self.col - n)
                elif final == b'K': self.grid[self.row][self.col:] = [' '] * (self.columns - self.col)
                elif final == b'M':
                    for _ in range(n):
                        self.grid.pop(self.row)
                        self.grid.append([' '] * self.columns)
                i = m.end()
                continue
            # Preserve the one-cell spinner and completion glyphs, including
            # reads split mid-scalar. Unrelated non-ASCII remains out of scope.
            if b in (0xc2, 0xe2):
                size = 2 if b == 0xc2 else 3
                token = data[i:i + size]
                if token in SCREEN_GLYPHS:
                    self.grid[self.row][self.col] = SCREEN_GLYPHS[token]
                    self.col = min(self.columns - 1, self.col + 1)
                    i += size
                    continue
                if len(token) < size and any(key.startswith(token) for key in SCREEN_GLYPHS):
                    break
            i += 1
            if b == 13: self.col = 0
            elif b == 10: self.down()
            elif b == 8: self.col = max(0, self.col - 1)
            elif 32 <= b < 127:
                self.grid[self.row][self.col] = chr(b)
                self.col = min(self.columns - 1, self.col + 1)
        self.pending = data[i:]

    def tail(self, rows=2):
        """Bounded diagnostic view of the newest rows (never a pass oracle)."""
        return [''.join(row).rstrip() for row in self.grid[-rows:]]

    def idle(self):
        """True only on the cursor row of a settled, empty composer.

        The live tail floats at the terminal's existing cursor row, so it owns
        that row and not necessarily the physical bottom: read the cursor, never
        `grid[-1]`. A stale completed prompt further up, a transcript row that
        merely ends with `>`, a modal editor line (Search>/Settings>/
        Address>/Provider>/API key>) and the busy spinner are all rejected.
        """
        if not 0 <= self.row < len(self.grid):
            return False
        column = min(max(self.col, 0), self.columns)
        line = ''.join(self.grid[self.row])
        return empty_at(line, column, prefix(self.columns)) or empty_at(line, column, '> ')

KEY = 'owned-loopback-background-fixture-key'
MODEL = 'fixture-model'
BATCH_PROMPT = 'background-pty-start-six-owned-services'
BATCH_ANSWER = 'background-pty-six-services-answer-marker'
PTY_START_PROMPT = 'background-pty-start-marker'
PTY_TITLE = 'Fixture listener'
PTY_MANAGE_PROMPT = 'background-pty-manage-marker'
PTY_REPORT = 'Checking the listener before stopping it.'
PTY_FIRST_ANSWER = 'background-pty-first-answer-marker'
PTY_FINAL_ANSWER = 'background-pty-final-answer-marker'
GATED_PROMPT = 'background-pty-finish-while-streaming'
GATED_PREFIX = 'gated-stream-prefix'
GATED_TAIL = 'gated-stream-tail'
SERVICES = 6
STOPPED_INDEX = 2
ID_PATTERN = re.compile(r'^[0-9a-f]+-[0-9]+$')
BOUND = 2 * 1024 * 1024
DARWIN = sys.platform == 'darwin'
INTERRUPTS = {signal.SIGTERM, signal.SIGINT}
_controller_interrupted = False
PASS_LINES = (
    'PASS background pty: 6 concurrent services, list/logs/status/stop, '
    'repeat stop, unknown id, exit reclaim',
    'PASS background pty: one App instance kept the service across two tasks '
    'and stopped it explicitly',
    'PASS background pty: running summary, read-only /jobs, silent stop and empty list',
    'PASS background pty: last job completed and activity cleared before foreground SSE tail',
    'PASS test-background: owned loopback services, no real API',
)

# Owned service: binds 127.0.0.1:0, reports pid/port through an owned marker
# file, prints one bounded startup line, then answers each request with its own
# identity. Only owned marker/lease files are used, never user configuration
# or application state.
SERVICE_SOURCE = '''\
import ctypes, os, socket, sys, time
marker, tag = sys.argv[1], sys.argv[2]
parent = os.getppid()
if sys.platform.startswith('linux'):
    PR_SET_PDEATHSIG = 1
    SIGKILL = 9
    if ctypes.CDLL(None, use_errno=True).prctl(PR_SET_PDEATHSIG, SIGKILL, 0, 0, 0) != 0:
        raise SystemExit('service: pdeathsig registration failed')
    # Registering after a parent death would leave an orphan serving forever.
    if os.getppid() != parent or parent <= 1:
        raise SystemExit('service: parent already gone before pdeathsig')
# Only exceptional/final fixture teardown removes this lease. Normal stop/exit
# assertions run before that, so the fallback cannot make broken App cleanup pass.
# The last-resort deadline also bounds an orphan if the runner itself is killed;
# it is deliberately longer than the existing per-case wait budgets combined.
lease = 'owned-service.lease'
until = time.monotonic() + 600
if not os.path.exists(lease):
    raise SystemExit('service: fixture already closed')
srv = socket.socket()
srv.settimeout(0.25)
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(('127.0.0.1', 0))
srv.listen(16)
port = srv.getsockname()[1]
print('SERVICE-%s-READY %d' % (tag, port), flush=True)
tmp = marker + '.tmp'
with open(tmp, 'w') as handle:
    handle.write('%d %d\\n' % (os.getpid(), port))
os.replace(tmp, marker)
while os.path.exists(lease) and time.monotonic() < until:
    if tag == 'gated' and os.path.exists(marker + '.finish'):
        break  # Natural success; the instance-wide cleanup lease is still live.
    try:
        conn, _ = srv.accept()
    except socket.timeout:
        continue
    try:
        conn.settimeout(0.5)
        conn.recv(4096)
        body = ('SERVICE-%s-OK' % tag).encode()
        conn.sendall(b'HTTP/1.1 200 OK\\r\\nContent-Length: ' + str(len(body)).encode()
                     + b'\\r\\nConnection: close\\r\\n\\r\\n' + body)
    except OSError:
        pass
    finally:
        conn.close()
'''


def service_command(tag):
    # exec keeps the service as Thin's direct child (including Linux pdeathsig).
    command = 'exec python3 -u owned_service.py svc-%s.marker %s' % (tag, tag)
    # The service ignores this final argument. The distinguishable tail tests
    # the full list command rather than matching just its compact status caption.
    return command + (' owned-list-command-tail' if tag == 'pty' else '')


# ---------------------------------------------------------------------------
# Canonical chat history helpers (the wire carries only chat completions here)
# ---------------------------------------------------------------------------

def tool_history(body):
    calls, results = [], {}
    for message in body['messages']:
        for call in message.get('tool_calls') or []:
            calls.append({'id': call['id'], 'name': call['function']['name'],
                          'arguments': call['function']['arguments']})
        if message.get('role') == 'tool':
            results[message['tool_call_id']] = message['content']
    return calls, results


def real_users(body):
    out = []
    for message in body['messages']:
        if message.get('role') != 'user':
            continue
        text = message.get('content')
        if isinstance(text, list):
            text = ''.join(part.get('text', '') for part in text)
        # Environment/Memory reference material is user-role context, never a turn.
        if isinstance(text, str) and not text.startswith('[Context material'):
            out.append(text)
    return out


def calls_after_last_user(body):
    messages = body['messages']
    start = 0
    for index, message in enumerate(messages):
        if message.get('role') != 'user':
            continue
        text = message.get('content')
        if isinstance(text, str) and text.startswith('[Context material'):
            continue
        start = index
    sliced = dict(body)
    sliced['messages'] = messages[start:]
    return tool_history(sliced)


def message_text(message):
    text = message.get('content')
    if isinstance(text, list):
        text = ''.join(part.get('text', '') for part in text if isinstance(part, dict))
    return text if isinstance(text, str) else ''


def require_first_turn_closed(body):
    """Prove turn 1 really finished before the manage turn exists.

    A queued steering message also adds a user row, so a two-user history alone
    is not proof. The start tool call must have its paired tool result and the
    assistant reply after that result must carry the first answer.
    """
    messages = body['messages']
    start = None
    for index, message in enumerate(messages):
        if message.get('role') == 'user' and message_text(message) == PTY_START_PROMPT:
            start = index
            break
    assert start is not None, 'first user turn missing from the second request'
    manage_index = None
    for index in range(start + 1, len(messages)):
        message = messages[index]
        if message.get('role') == 'user' and PTY_MANAGE_PROMPT in message_text(message):
            manage_index = index
            break
    assert manage_index is not None, 'manage user turn missing from the second request'
    assert start < manage_index, 'manage turn must start after the first user turn'
    call_id, result_at = None, None
    for index in range(start + 1, manage_index):
        message = messages[index]
        for call in message.get('tool_calls') or []:
            assert call_id is None, 'first turn must issue exactly one bash call'
            assert call['function']['name'] == 'bash', 'first turn must start the service'
            call_id = call['id']
        if message.get('role') == 'tool' and message.get('tool_call_id') == call_id:
            result_at = index
    assert call_id is not None, 'first turn never issued its bash call'
    assert result_at is not None, 'first turn bash call has no paired tool result'
    for message in messages[result_at + 1:manage_index]:
        if message.get('role') == 'assistant' and PTY_FIRST_ANSWER in message_text(message):
            return
    raise AssertionError('first answer never followed the paired bash result')


def parse_json(text, label):
    assert isinstance(text, str), '%s result must be tool text' % label
    assert len(text) <= 256 * 1024, '%s result must stay bounded' % label
    try:
        value = json.loads(text)
    except json.JSONDecodeError:
        raise AssertionError('%s result must be one JSON object, got %r' % (label, text[:96]))
    assert isinstance(value, dict), '%s result must be a JSON object' % label
    return value


def tool_call(index, name, args, prefix='bg'):
    """One canonical tool call with an explicit id namespace.

    The call id must be unique across the whole App instance, not just within
    one task, so unrelated tasks in one instance use their own `prefix`.
    """
    return {'kind': 'tool', 'id': '%s%d' % (prefix, index), 'name': name, 'args': args}


def require_id(receipt, label):
    assert isinstance(receipt, dict), '%s receipt must be a JSON object' % label
    value = receipt.get('id')
    assert isinstance(value, str) and ID_PATTERN.match(value), \
        '%s must return an instance id, got %r' % (label, value)
    assert len(value) <= 64 and '\0' not in value, '%s id must be bounded' % label
    return value


def require_rejected(text, label):
    """Unknown/foreign ids are explicit errors, never an empty success."""
    assert isinstance(text, str) and text, '%s must be tool text' % label
    assert len(text) <= 4096, '%s error text must stay bounded' % label
    try:
        parsed = json.loads(text)
    except json.JSONDecodeError:
        parsed = text
    if isinstance(parsed, str):
        assert re.match(r'^[A-Za-z][A-Za-z0-9_]*$', parsed), \
            '%s must be a bare error name, got %r' % (label, text[:96])
        return
    assert isinstance(parsed, dict), '%s must be an encoded error object' % label
    flatten = json.dumps(parsed)
    assert 'SERVICE-' not in flatten, '%s leaked service output' % label
    assert parsed.get('is_error') is True or parsed.get('status') in ('failed', 'rejected') \
        or 'error' in parsed, '%s must be an explicit error, got %r' % (label, text[:96])


# ---------------------------------------------------------------------------
# Owned 127.0.0.1 model server
# ---------------------------------------------------------------------------

class Model(http.server.BaseHTTPRequestHandler):
    suggestions = Suggestions()
    plan = None
    failed = None
    requests = 0

    def log_message(self, *_):
        pass

    def do_GET(self):
        type(self).failed = AssertionError('unexpected metadata/network GET')
        self.send_error(500)

    def do_POST(self):
        try:
            size = int(self.headers['Content-Length'])
            assert size <= 512 * 1024, 'request byte bound'
            body = json.loads(self.rfile.read(size))
            assert self.headers.get('Authorization') == 'Bearer ' + KEY, 'owned key header'
            assert body.get('stream') is True, 'all model requests must stream'
            if self.suggestions.reply(self, body):
                return
            assert body.get('tools'), 'background turns declare tools'
            type(self).requests += 1
            value = type(self).plan(body)
            if value['kind'] == 'tool':
                delta = {'tool_calls': [{'index': 0, 'id': value['id'], 'type': 'function',
                                         'function': {'name': value['name'],
                                                      'arguments': json.dumps(value['args'])}}]}
                if 'report' in value:
                    delta['content'] = value['report']
                finish = 'tool_calls'
            else:
                delta, finish = {'content': value['text']}, 'stop'
            self.send_response(200)
            self.send_header('Content-Type', 'text/event-stream')
            self.end_headers()
            frames = [
                {'choices': [{'index': 0, 'delta': delta, 'finish_reason': None}]},
                {'choices': [{'index': 0, 'delta': {}, 'finish_reason': finish}],
                 'usage': {'prompt_tokens': 100, 'completion_tokens': 5, 'total_tokens': 105}},
            ]
            for index, frame in enumerate(frames):
                if index == 1 and finish == 'stop':
                    self.suggestions.complete(body)
                self.wfile.write(b'data: ' + json.dumps(frame).encode() + b'\n\n')
                if index == 0 and 'tail_gate' in value:
                    self.wfile.flush()
                    assert value['tail_gate'].wait(8), 'foreground tail was never released'
                    tail = {'choices': [{'index': 0, 'delta': {'content': GATED_TAIL},
                                         'finish_reason': None}]}
                    self.wfile.write(b'data: ' + json.dumps(tail).encode() + b'\n\n')
            self.wfile.write(b'data: [DONE]\n\n')
        except Exception as error:  # noqa: BLE001 - reported by the runner
            type(self).failed = error
            try:
                self.send_error(500)
            except Exception:  # noqa: BLE001
                pass


# ---------------------------------------------------------------------------
# Owned service liveness probes (real sockets, never sleeps as proof)
# ---------------------------------------------------------------------------

def pid_state(pid):
    """Conservative current-PID observation, not authority to signal that PID.

    kill(pid, 0) sends no signal. ESRCH is corroborated with POSIX ps because
    Darwin may expose zombies differently from live processes. A zombie is
    still present/unreaped, never cleanup success; permissions, query failures
    and inconsistent snapshots are unknown, never evidence of reclamation.
    PID reuse can therefore fail a test conservatively, but cannot kill anyone.
    """
    assert pid > 1, 'owned service must have a positive, non-init pid'
    try:
        os.kill(pid, 0)
        exists = True
    except ProcessLookupError:
        exists = False
    except OSError:
        return 'unknown'
    try:
        result = subprocess.run(
            ['/bin/ps', '-p', str(pid), '-o', 'pid=', '-o', 'stat='],
            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            env={'PATH': '/usr/bin:/bin', 'LC_ALL': 'C'}, timeout=2, check=False)
    except (OSError, subprocess.TimeoutExpired):
        return 'unknown'
    fields = result.stdout.split()
    if result.returncode == 1 and not fields and not result.stderr.strip():
        return 'unknown' if exists else 'gone'
    if (result.returncode != 0 or len(fields) != 2 or fields[0] != str(pid).encode()
            or not re.fullmatch(rb'[A-Za-z][A-Za-z0-9+<NLsl-]*', fields[1])):
        return 'unknown'
    if fields[1].startswith(b'Z'):
        return 'zombie'
    return 'present' if exists else 'unknown'


class Owned:
    def __init__(self, project):
        self.project = project
        self.alive = {}

    def marker(self, tag):
        return self.project / ('svc-%s.marker' % tag)

    def probe(self, tag):
        pid, port = self.alive[tag]
        with socket.create_connection(('127.0.0.1', port), timeout=2) as conn:
            conn.sendall(b'GET / HTTP/1.0\r\n\r\n')
            reply = conn.recv(4096)
        assert ('SERVICE-%s-OK' % tag).encode() in reply, 'service %s did not answer' % tag
        assert pid_state(pid) == 'present', 'service %s pid is not provably live' % tag
        return pid, port

    def wait_ready(self, tag, deadline=8.0):
        """Boundedly wait for the service's own bound port, then probe it."""
        until = time.monotonic() + deadline
        while time.monotonic() < until:
            try:
                text = self.marker(tag).read_text()
            except OSError:
                text = ''
            fields = text.split()
            if (len(fields) == 2 and fields[0].isdigit() and fields[1].isdigit()
                    and int(fields[0]) > 1 and 0 < int(fields[1]) < 65536):
                self.alive[tag] = (int(fields[0]), int(fields[1]))
                try:
                    return self.probe(tag)
                except OSError:
                    pass
            time.sleep(0.02)
        raise AssertionError('service %s never bound an owned loopback socket' % tag)

    def wait_stopped(self, tag, deadline=10.0):
        pid, port = self.alive[tag]
        until = time.monotonic() + deadline
        while time.monotonic() < until:
            if pid_state(pid) == 'gone':
                try:
                    with socket.create_connection(('127.0.0.1', port), timeout=0.5):
                        pass
                except ConnectionRefusedError:
                    return
                except OSError:
                    pass  # Timeout/permissions are not proof that a socket closed.
            time.sleep(0.02)
        raise AssertionError('stopped service %s still owns pid/socket' % tag)

    def cancel(self):
        # Never TERM/KILL a cached service PID: Thin may already have reaped it.
        # A private lease lets only our service code stop itself on failure.
        (self.project / 'owned-service.lease').unlink(missing_ok=True)

    def wait_cleanup(self):
        # A failure can occur after launch but before wait_ready records a PID.
        for marker in self.project.glob('svc-*.marker'):
            fields = marker.read_text().split()
            assert (len(fields) == 2 and fields[0].isdigit() and fields[1].isdigit()
                    and int(fields[0]) > 1 and 0 < int(fields[1]) < 65536), 'invalid owned marker'
            self.alive[marker.name[4:-7]] = (int(fields[0]), int(fields[1]))
        for tag in list(self.alive):
            self.wait_stopped(tag)


# ---------------------------------------------------------------------------
# Planned model replies
# ---------------------------------------------------------------------------

def batch_plan(owned, ids, screen_gate):
    state = {'ids': ids, 'phase': 0, 'log_runs': 0}

    def plan(body):
        calls, results = calls_after_last_user(body)
        done = len(calls)
        if 0 < done <= SERVICES:
            receipt = parse_json(results[calls[done - 1]['id']], 'bash')
            state['ids'].append(require_id(receipt, 'bash background start'))
            owned.wait_ready(str(done - 1))
        if done < SERVICES:
            return tool_call(done, 'bash', {'command': service_command(str(done)), 'background': True, 'title': f'Worker {done}'})
        if done == SERVICES:
            assert len(set(state['ids'])) == SERVICES, 'each service needs a distinct id'
            for index in range(SERVICES):
                owned.probe(str(index))
            # Keep six real services live while the PTY checks the complete band
            # and edits its draft. Advancing now would race the middle-job stop.
            assert screen_gate.wait(8), 'six-job frame and draft were never observed'
            return tool_call(done, 'background', {'action': 'list', 'limit': 20})
        if done == SERVICES + 1:
            listed = parse_json(results[calls[done - 1]['id']], 'background list')
            flattened = json.dumps(listed)
            for identity in state['ids']:
                assert identity in flattened, 'list lost a started service'
            return tool_call(done, 'background', {'action': 'logs', 'id': state['ids'][STOPPED_INDEX],
                                                  'stdout_offset': 0, 'stderr_offset': 0})
        if state['phase'] == 0:
            logs = parse_json(results[calls[done - 1]['id']], 'background logs')
            if 'SERVICE-%d-READY' % STOPPED_INDEX not in json.dumps(logs):
                state['log_runs'] += 1
                assert state['log_runs'] <= 8, 'service stdout never reached the bounded log ring'
                return tool_call(done, 'background', {'action': 'logs', 'id': state['ids'][STOPPED_INDEX],
                                                      'stdout_offset': 0, 'stderr_offset': 0})
            state['phase'] = 1
            return tool_call(done, 'background', {'action': 'stop', 'id': state['ids'][STOPPED_INDEX]})
        if state['phase'] == 1:
            stopped = parse_json(results[calls[done - 1]['id']], 'background stop')
            assert state['ids'][STOPPED_INDEX] in json.dumps(stopped), 'stop must echo the stopped id'
            owned.wait_stopped(str(STOPPED_INDEX))
            for sibling in range(SERVICES):
                if sibling == STOPPED_INDEX:
                    continue
                owned.probe(str(sibling))
            state['phase'] = 2
            return tool_call(done, 'background', {'action': 'status', 'id': state['ids'][STOPPED_INDEX]})
        if state['phase'] == 2:
            status = parse_json(results[calls[done - 1]['id']], 'background status')
            assert state['ids'][STOPPED_INDEX] in json.dumps(status), 'status must echo the id'
            state['phase'] = 3
            return tool_call(done, 'background', {'action': 'stop', 'id': state['ids'][STOPPED_INDEX]})
        if state['phase'] == 3:
            again = parse_json(results[calls[done - 1]['id']], 'background repeat stop')
            assert state['ids'][STOPPED_INDEX] in json.dumps(again), 'repeat stop must serve the record'
            state['phase'] = 4
            return tool_call(done, 'background', {'action': 'status', 'id': 'deadbeef-4242'})
        if state['phase'] == 4:
            require_rejected(results[calls[done - 1]['id']], 'unknown background id')
            state['phase'] = 5
            return {'kind': 'text', 'text': BATCH_ANSWER}
        raise AssertionError('unexpected extra batch request')

    return plan


def pty_plan(owned, state):
    batch = batch_plan(owned, state['batch_ids'], state['batch_gate'])

    def plan(body):
        users = real_users(body)
        if users == [PTY_START_PROMPT, PTY_MANAGE_PROMPT, GATED_PROMPT]:
            assert state['phase'] == 3 and state['gated_id'] is None, 'unexpected gated request'
            calls, results = calls_after_last_user(body)
            if not calls:
                return tool_call(0, 'bash', {'command': service_command('gated'), 'background': True},
                                 prefix='pty-gated-')
            assert len(calls) == 1 and calls[0]['id'] == 'pty-gated-0'
            state['gated_id'] = require_id(parse_json(results[calls[0]['id']], 'bash'), 'gated start')
            owned.wait_ready('gated')
            return {'kind': 'text', 'text': GATED_PREFIX + '\n\n', 'tail_gate': state['tail_gate']}
        if users == [PTY_START_PROMPT, PTY_MANAGE_PROMPT, GATED_PROMPT, BATCH_PROMPT]:
            assert state['phase'] == 3, 'batch turn before explicit stop'
            return batch(body)
        if users == [PTY_START_PROMPT] and state['turn'] == 0:
            calls, results = calls_after_last_user(body)
            if not calls:
                return tool_call(0, 'bash', {'command': service_command('pty'), 'background': True, 'title': PTY_TITLE},
                                 prefix='pty-start-')
            assert calls[0]['name'] == 'bash', 'first task must start the service'
            state['pty_id'] = require_id(parse_json(results[calls[0]['id']], 'bash'), 'bash background start')
            owned.wait_ready('pty')
            state['turn'] = 1
            return {'kind': 'text', 'text': PTY_FIRST_ANSWER}
        assert state['turn'] == 1, 'manage turn before the start turn closed: %r' % (state['turn'],)
        assert users == [PTY_START_PROMPT, PTY_MANAGE_PROMPT], 'unexpected user turns: %r' % (users,)
        require_first_turn_closed(body)
        calls, results = calls_after_last_user(body)
        done = len(calls)
        # The service must still answer after its starting task finished, but a
        # running stop is already in flight once the receipt was parsed.
        if done == 0 or state['phase'] < 2:
            owned.probe('pty')
        if done == 0:
            return tool_call(done, 'background', {'action': 'status', 'id': state['pty_id']},
                             prefix='pty-manage-') | {'report': PTY_REPORT}
        if state['phase'] == 0:
            status = parse_json(results[calls[done - 1]['id']], 'background status')
            assert state['pty_id'] in json.dumps(status), 'status must echo the started id'
            state['phase'] = 1
            return tool_call(done, 'background', {'action': 'logs', 'id': state['pty_id'],
                                                  'stdout_offset': 0, 'stderr_offset': 0},
                             prefix='pty-manage-')
        if state['phase'] == 1:
            logs = parse_json(results[calls[done - 1]['id']], 'background logs')
            if 'SERVICE-pty-READY' not in json.dumps(logs):
                state['log_runs'] += 1
                assert state['log_runs'] <= 8, 'service stdout never reached the bounded log ring'
                return tool_call(done, 'background', {'action': 'logs', 'id': state['pty_id'],
                                                      'stdout_offset': 0, 'stderr_offset': 0},
                                 prefix='pty-manage-')
            state['phase'] = 2
            return tool_call(done, 'background', {'action': 'stop', 'id': state['pty_id']},
                             prefix='pty-manage-') | {'report': ' '}
        if state['phase'] == 2:
            stopped = parse_json(results[calls[done - 1]['id']], 'background stop')
            assert state['pty_id'] in json.dumps(stopped), 'stop must echo the id'
            owned.wait_stopped('pty')
            state['phase'] = 3
            assert state['stop_gate'].wait(10), 'stop receipt did not appear below its tool'
            return {'kind': 'text', 'text': PTY_FINAL_ANSWER}
        raise AssertionError('unexpected extra pty-model request')

    return plan


# ---------------------------------------------------------------------------
# Owned CLI/PTY runs
# ---------------------------------------------------------------------------

def write_config(home, url):
    (home / '.thin').mkdir(parents=True, exist_ok=True)
    config = {
        'llm': {'default': 'owned/' + MODEL, 'providers': {'owned': {
            'base_url': url,
            'api_key': KEY,
            # The PTY checks the blank-boundary case. Declare capabilities so
            # there is no genuine configuration warning between jobs and input.
            'models': {MODEL: {'protocol': 'chat', 'context_tokens': 32768,
                               'reasoning': {'map': {'off': 'none', 'high': 'high'}}}},
        }}},
        'limits': {'request_timeout_ms': 10000,
                   'command_timeout_ms': 8000},
    }
    path = home / '.thin' / 'config.json'
    payload = (json.dumps(config) + '\n').encode()
    path.write_bytes(payload)
    path.chmod(0o600)
    return path, payload


def prepare(workspace, name, url):
    root = workspace / name
    home, project = root / 'home', root / 'project'
    project.mkdir(parents=True)
    (project / 'owned_service.py').write_text(SERVICE_SOURCE)
    (project / 'owned-service.lease').touch(mode=0o600)
    path, payload = write_config(home, url)
    return home, project, path, payload


def owned_env(home, workspace):
    # Avoid shared runtime/config/cache locations. A short /tmp base
    # is selected in main: Darwin sockaddr_un.sun_path is only 104 bytes.
    runtime = workspace / 'runtime'
    runtime.mkdir(mode=0o700, exist_ok=True)
    assert runtime.is_absolute() and (runtime.stat().st_mode & 0o777) == 0o700, 'owned runtime must be an absolute 0700 directory'
    assert len(os.fsencode(runtime)) + 14 + 32 + 5 < 104, 'AF_UNIX socket path budget exceeded'
    return {'PATH': '/usr/bin:/bin', 'HOME': str(home),
            'XDG_RUNTIME_DIR': str(runtime), 'XDG_CONFIG_HOME': str(home / '.config'),
            'XDG_CACHE_HOME': str(home / '.cache'), 'XDG_DATA_HOME': str(home / '.local/share'),
            'XDG_STATE_HOME': str(home / '.local/state'),
            'LANG': 'C.UTF-8', 'TERM': 'xterm-256color'}


class ControllerInterrupted(Exception):
    pass


def on_controller_interrupt(_signum, _frame):
    global _controller_interrupted
    # Repeated watchdog signals must not interrupt cleanup already unwinding.
    if not _controller_interrupted:
        _controller_interrupted = True
        raise ControllerInterrupted()


@contextlib.contextmanager
def ownership_handoff():
    if not DARWIN:
        yield None
        return
    previous = signal.pthread_sigmask(signal.SIG_BLOCK, INTERRUPTS)
    try:
        yield previous
    finally:
        signal.pthread_sigmask(signal.SIG_SETMASK, previous)


def restore_child_signals(mask):
    for sig in INTERRUPTS | {signal.SIGHUP, signal.SIGTTOU}:
        signal.signal(sig, signal.SIG_DFL)
    signal.pthread_sigmask(signal.SIG_SETMASK, mask)


def stop_child(child):
    # poll/wait reap the child. Never signal its cached PID/PGID afterwards.
    # Each CLI owns its session; separate worker/service groups are not targets.
    if child is None or child.poll() is not None:
        return
    try:
        os.killpg(child.pid, signal.SIGTERM)
    except ProcessLookupError:
        pass
    try:
        child.wait(timeout=5)
    except subprocess.TimeoutExpired:
        if child.poll() is None:
            try:
                os.killpg(child.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
        child.wait(timeout=5)


def cleanup(owned, child, fds=()):
    with ownership_handoff():
        owned.cancel()
        try:
            stop_child(child)
        finally:
            try:
                if child is not None:
                    for stream in (child.stdin, child.stdout, child.stderr):
                        if stream is not None:
                            stream.close()
            finally:
                try:
                    for fd in fds:
                        if fd is not None:
                            os.close(fd)
                finally:
                    owned.wait_cleanup()


def run_pty(app, workspace, url, start_server=None):
    home, project, config_path, config_bytes = prepare(workspace, 'pty', url)
    owned, state = Owned(project), {'turn': 0, 'phase': 0, 'log_runs': 0, 'pty_id': None, 'batch_ids': []}
    state.update(gated_id=None, stop_gate=threading.Event(), tail_gate=threading.Event(), batch_gate=threading.Event())
    Model.plan = pty_plan(owned, state)
    Model.failed = None
    child = None
    master = slave = None
    capture = bytearray()
    # The list row fits the full command; the status row uses its safe caption.
    screen = Screen(126)

    def settled(marker=b''):
        """True only when the newest completed frame is idle and nothing is mid-frame.

        `marker` must already be on screen and inside that same completed frame,
        so a body-only half frame followed by a stale idle footer can never pass.
        """
        end = capture.rfind(FRAME_END)
        if end < 0 or capture.rfind(SYNC_BEGIN) > end:
            return False
        if marker:
            position = capture.find(marker)
            if position < 0 or position > end:
                return False
        return screen.idle()

    def diagnostic(label):
        # Owned fake fixture only: bounded frames, no credential or model text.
        return ('pty wait not satisfied: %s; requests=%d turn=%d phase=%d screen=%r capture=%r'
                % (label, Model.requests, state['turn'], state['phase'],
                   screen.tail(2), bytes(capture[-1200:])))

    def pump_until(predicate, label, timeout=60):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if Model.failed:
                raise Model.failed
            if predicate():
                return
            ready, _, _ = select.select([master], [], [], min(0.05, max(0.0, deadline - time.monotonic())))
            if ready:
                try:
                    data = os.read(master, 65536)
                except OSError as error:
                    if error.errno != errno.EIO:
                        raise
                    data = b''
                if data:
                    capture.extend(data)
                    assert len(capture) <= BOUND, 'pty output bound'
                    screen.feed(data)
            if child.poll() is not None and not predicate():
                raise AssertionError('interactive app exited early during %s: %s'
                                     % (label, child.returncode))
        raise AssertionError(diagnostic(label) + '; bounded wait expired')

    def visible_rows():
        return [''.join(row).strip() for row in screen.grid]

    def jobs_panel(expected, *, pasted=False):
        # No delay or captured transcript as a pass oracle. Confirm the filtered
        # root choice, wait for newly rendered list rows, then Esc back to an
        # empty composer with those rows gone. Both actions must be local.
        requests = Model.requests

        def key(data, predicate, label):
            start = len(capture)
            os.write(master, data)
            pump_until(lambda: capture.endswith(FRAME_END, start) and predicate(), label)

        if pasted:
            # One PTY write: the trailing CR must leave the exact draft and caret intact.
            key(b'\x1b[200~/jobs\x1b[201~\r', lambda: draft_at('/jobs', 5, busy=False),
                'pasted /jobs stays in the composer until a separate Enter')
        else:
            key(b'/jobs', lambda: any(line.startswith('> /jobs ') for line in visible_rows()),
                'filtered /jobs command')
        empty = 'No running background jobs'

        def list_rows():
            # Rows start with the full job id. Neither a tool/notification in
            # the transcript nor an updating background: footer can match.
            return [line for line in visible_rows() if ID_PATTERN.fullmatch(line.split(' ', 1)[0])]

        def listed():
            rows = list_rows()
            if not expected:
                return not rows and empty in visible_rows()
            return len(rows) == len(expected) and all(
                line.startswith(identity + ' ') and line.endswith(command)
                for line, (identity, command) in zip(rows, reversed(expected)))

        assert not list_rows() and empty not in visible_rows()
        key(b'\r', listed, 'read-only jobs list')
        key(b'\x1b', lambda: screen.idle() and empty not in visible_rows() and not list_rows(),
            'Esc dismisses jobs list')
        assert Model.requests == requests, '/jobs sent a main request'

    def background_band(commands):
        # Physical rows, preserving indentation. No transcript/tool row, old
        # latest-only summary, duplicate header or stale sibling may satisfy it.
        rows = [''.join(row).rstrip() for row in screen.grid]
        headers = [i for i, line in enumerate(rows) if re.fullmatch(r'Background [·•◦] \d+ active', line)]
        if any(line.strip() == 'Background' or ACTIVE_ROW.match(line) or line.startswith('background:') for line in rows):
            return False
        if not commands:
            return not headers
        # An idle composer and an active answer have no duplicate status.
        gap = screen.row - (2 if rows[screen.row - 1] else 1)
        first = gap - 1 - len(commands)
        if first < 0 or rows[gap] or rows[screen.row - 1] == 'Ready':
            return False
        return headers == [first] and re.fullmatch(f'Background [•◦] {len(commands)} active', rows[first]) and all(
            re.fullmatch('  ' + re.escape(command) + ' {2,}' + ELAPSED, rows[first + i])
            for i, command in enumerate(commands, 1))

    def draft_at(draft, caret, busy):
        line = ''.join(screen.grid[screen.row]).rstrip()
        return any(line == decoration + draft and screen.col == len(decoration) + caret
                   for decoration in (with_context(prefix(screen.columns, marker=ch), line) for ch in (SPINNERS if busy else ('',))))

    def child_setup():
        if DARWIN:
            # Stay in the controller's session, but own the foreground group.
            signal.signal(signal.SIGTTOU, signal.SIG_IGN)
            os.setpgid(0, 0)
            os.tcsetpgrp(0, os.getpid())
            restore_child_signals(child_mask)
        else:
            os.setsid()
            fcntl.ioctl(0, termios.TIOCSCTTY, 0)

    try:
        # Setup/exec failures share the same cleanup as all PTY wait failures.
        with ownership_handoff():
            master, slave = pty.openpty()
        if DARWIN:
            assert os.getsid(0) == os.getpid(), 'private session controller required'
            assert all(not os.isatty(fd) for fd in (0, 1, 2)), 'non-TTY controller stdio required'
            signal.signal(signal.SIGHUP, signal.SIG_IGN)
            signal.signal(signal.SIGTTOU, signal.SIG_IGN)
            # Acquire only this just-opened slave; retain it through Thin's exit.
            fcntl.ioctl(slave, 0x20007461, 0)  # Darwin TIOCSCTTY, SDK-verified.
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack('HHHH', 24, screen.columns, 0, 0))
        original = termios.tcgetattr(slave)
        original_flags = fcntl.fcntl(slave, fcntl.F_GETFL) if DARWIN else None
        if DARWIN:
            assert threading.active_count() == 1, 'single-threaded preexec controller required'
        with ownership_handoff() as child_mask:
            # Only the owned loopback provider is configured, so no official
            # provider is eligible for automatic metadata discovery.
            child = subprocess.Popen([app], stdin=slave,
                                     stdout=slave, stderr=slave, cwd=project, preexec_fn=child_setup,
                                     env=owned_env(home, workspace))
            # child ownership is established before any fallible parent setup.
            if DARWIN:
                try:
                    os.setpgid(child.pid, child.pid)
                except OSError as error:
                    if error.errno != errno.EACCES:
                        raise
                    assert os.getpgid(child.pid) == child.pid, 'owned child group mismatch'
                os.tcsetpgrp(slave, child.pid)
        if start_server is not None:
            # Darwin forks before any HTTP thread exists; the listener is bound.
            # Block owner interrupts in the new server and its request threads.
            with ownership_handoff():
                start_server()
        pump_until(lambda: settled() and MODEL in visible_rows()[screen.row], 'configured idle frame')
        jobs_panel([])
        os.write(master, PTY_START_PROMPT.encode() + b'\r')
        # An answer fragment is not proof that the first Task settled: the next
        # prompt may only be sent once a completed frame carries the answer and
        # ends on an idle composer, otherwise it becomes steering for that turn.
        pump_until(lambda: settled(PTY_FIRST_ANSWER.encode()), 'first answer settled frame')
        # The first task only sends its final once the service really answered;
        # confirm that marker after the frame, because waiting on it earlier
        # leaves the foreground PTY unread while the app is still writing.
        owned.wait_ready('pty')
        identity = state['pty_id']
        pump_until(lambda: settled() and background_band([PTY_TITLE]),
                   'live title and elapsed time above the composer gap')
        def job_line():
            return next(row for row in visible_rows() if row.startswith(PTY_TITLE + ' '))

        cursor = screen.row
        previous_heading = next(line for line in visible_rows() if line.startswith('Background '))
        pump_until(lambda: settled() and background_band([PTY_TITLE]) and previous_heading not in visible_rows(),
                   'background dot alternates while idle')
        assert screen.row == cursor, 'background dot moved the composer'
        previous = job_line()
        pump_until(lambda: settled() and background_band([PTY_TITLE]) and job_line() != previous,
                   'background elapsed clock advances without foreground work')
        jobs_panel([(identity, service_command('pty'))], pasted=True)
        owned.probe('pty')
        os.write(master, PTY_MANAGE_PROMPT.encode() + b'\r')

        def stopped_with_tools_visible():
            rows = visible_rows()[:screen.row]
            if state['phase'] != 3 or not capture.endswith(FRAME_END) or not background_band([]):
                return False
            prefix = f'│ #{3 + state["log_runs"]:02d} '
            return (all(PTY_TITLE not in row for row in rows)
                    and sum(PTY_REPORT in row for row in rows) == 1
                    and any(row.startswith(prefix) and 'background stop' in row
                            and '● ' + PTY_REPORT in rows[:i] for i, row in enumerate(rows)))

        pump_until(stopped_with_tools_visible, 'stopped job disappears while the report and stop tool stay visible')
        state['stop_gate'].set()
        pump_until(lambda: settled(PTY_FINAL_ANSWER.encode()), 'final answer settled frame')
        rows = visible_rows()
        assert sum(PTY_REPORT in row for row in rows) == 1
        assert rows.index('✓ ' + PTY_REPORT) < rows.index(PTY_FINAL_ANSWER)
        assert not any('background stop' in row for row in rows)
        owned.wait_stopped('pty')
        assert background_band([]) and all(PTY_TITLE not in row for row in visible_rows())
        jobs_panel([])

        # The server sends only the prefix until we release this exact request.
        # Require complete frames and use grid rows, never capture/history text.
        # The marker is answer-only, never present in a prompt or tool command.
        def gated_busy_frame():
            row = ''.join(screen.grid[screen.row])
            return (capture.endswith(FRAME_END) and GATED_PREFIX in visible_rows()[:screen.row]
                    and any(empty_at(row, screen.col, prefix(screen.columns, marker=ch)) for ch in SPINNERS))

        before = Model.requests
        os.write(master, GATED_PROMPT.encode() + b'\r')
        pump_until(lambda: gated_busy_frame() and state['gated_id'] is not None
                   and background_band(['python3 …']),
                   'gated answer prefix, busy composer and last running job')
        owned.probe('gated')
        frame_start = len(capture)
        (project / 'svc-gated.marker.finish').touch(exist_ok=False)
        owned.wait_stopped('gated')  # Reaped PID and closed socket, without touching the lease.
        pump_until(lambda: capture.endswith(FRAME_END, frame_start) and gated_busy_frame()
                   and background_band([]) and all('python3 …' not in row for row in visible_rows()),
                   'last job and heading disappear silently while foreground tail is held')
        assert Model.requests == before + 2, 'unexpected extra gated model request'
        state['tail_gate'].set()
        pump_until(lambda: capture.endswith(FRAME_END) and screen.idle()
                   and GATED_PREFIX in visible_rows()[:screen.row] and GATED_TAIL in visible_rows()[:screen.row],
                   'gated foreground answer continued and settled')
        assert Model.requests == before + 2, 'foreground request replayed'

        os.write(master, BATCH_PROMPT.encode() + b'\r')
        commands = [f'Worker {i}' for i in range(SERVICES)]
        pump_until(lambda: len(state['batch_ids']) == SERVICES and capture.endswith(FRAME_END) and background_band(commands),
                   'six simultaneous jobs: ordered indented rows, static marker/command/elapsed, no IDs')
        start = len(capture)
        draft = 'keep-draft'
        os.write(master, draft.encode() + b'\x1b[D')
        pump_until(lambda: capture.endswith(FRAME_END, start) and background_band(commands)
                   and draft_at(draft, len(draft) - 1, busy=True), 'unsent edit with cursor inside draft')
        state['batch_gate'].set()
        active = [(identity, service_command(str(index))) for index, identity in enumerate(state['batch_ids'])
                  if index != STOPPED_INDEX]
        assert len(active) == SERVICES - 1
        survivors = [command for i, command in enumerate(commands) if i != STOPPED_INDEX]
        pump_until(lambda: capture.endswith(FRAME_END) and BATCH_ANSWER in visible_rows()[:screen.row]
                   and background_band(survivors) and draft_at(draft, len(draft) - 1, busy=False),
                   'middle job removed, siblings ordered, same editable draft and cursor')
        start = len(capture)
        os.write(master, b'\x1b[C' + b'\x7f' * len(draft))
        pump_until(lambda: capture.endswith(FRAME_END, start) and screen.idle() and background_band(survivors),
                   'edit and clear draft without submitting it')
        jobs_panel(active)
        for index in range(SERVICES):
            if index != STOPPED_INDEX:
                owned.probe(str(index))
        os.write(master, b'\x04')
        pump_until(lambda: child.poll() is not None, 'exit after Ctrl-D')
        assert child.wait(timeout=10) == 0, 'interactive app exit status'
        restored = termios.tcgetattr(slave)
        if DARWIN:
            # Only verified kernel history bits are normalized, not configuration.
            original = list(original)
            restored[3] &= ~termios.PENDIN
            original[3] &= ~termios.PENDIN
            flags = fcntl.fcntl(slave, fcntl.F_GETFL)
            assert (flags & ~0x00010000) == (original_flags & ~0x00010000), \
                'tty flags were not restored'  # Darwin FWASWRITTEN.
        assert restored == original, 'termios was not restored'
        output = capture.decode('utf-8', 'replace')
        assert KEY not in output, 'credential leaked to the terminal'
        assert config_path.read_bytes() == config_bytes, 'interactive run rewrote the config'
        assert not (home / '.thin' / 'sessions').exists(), 'session recorded under HOME'
        assert list((project / '.thin' / 'sessions').glob('*.jsonl')), 'accepted interactive session not recorded'
        # Prove exit cleanup before finally withdraws the service lease.
        for index in range(SERVICES):
            owned.wait_stopped(str(index))
    finally:
        state['stop_gate'].set()  # Unblock the request thread on any PTY/assertion failure.
        state['tail_gate'].set()
        state['batch_gate'].set()
        cleanup(owned, child, (master, slave))


def close_model_server(server, thread):
    try:
        if thread.is_alive():
            server.shutdown()
    finally:
        # Finish Darwin's non-daemon request threads as well as serve_forever.
        server.server_close()
        if thread.ident is not None:
            thread.join(timeout=5)
            assert not thread.is_alive(), 'owned model server did not stop'


def stop_controller(controller):
    # Only the exact, unreaped controller is signalled, never its whole session.
    if controller.poll() is not None:
        return
    controller.terminate()
    try:
        controller.wait(timeout=12)
    except subprocess.TimeoutExpired:
        if controller.poll() is None:
            controller.kill()
        controller.wait(timeout=5)


def run_controller(app):
    controller = None
    try:
        with ownership_handoff():
            controller = subprocess.Popen(
                [sys.executable, str(Path(__file__).resolve()), '--owned-controller', app],
                start_new_session=True, stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        out, err = controller.communicate(timeout=420)
        # Never forward captured terminal/model text, exception messages or keys.
        # Failures expose only a strictly parsed type and source line number.
        if controller.returncode != 0:
            for line in err.splitlines():
                match = re.fullmatch(
                    rb'FAIL background controller: ([A-Za-z_][A-Za-z0-9_]{0,79}) line=([0-9]{1,7})', line)
                if match:
                    print('FAIL background controller: %s line=%d'
                          % (match[1].decode('ascii'), int(match[2])), file=sys.stderr)
            raise AssertionError('owned background controller failed')
        assert out.splitlines() == [line.encode('ascii') for line in PASS_LINES], \
            'owned controller did not return the fixed pass evidence'
        for line in PASS_LINES:
            print(line)
    finally:
        if controller is not None:
            with ownership_handoff():
                try:
                    # TERM unwinds controller finally blocks. Allow its owned
                    # Thin cleanup/server teardown 12s before last-resort KILL.
                    stop_controller(controller)
                finally:
                    controller.stdout.close()
                    controller.stderr.close()


def report_safe_failure(error):
    source_line = 0
    trace = error.__traceback__
    while trace is not None:
        if trace.tb_frame.f_code.co_filename == __file__:
            source_line = trace.tb_lineno
        trace = trace.tb_next
    name = type(error).__name__
    if not re.fullmatch(r'[A-Za-z_][A-Za-z0-9_]{0,79}', name):
        name = 'Exception'
    print('FAIL background controller: %s line=%d' % (name, source_line), file=sys.stderr)


def main():
    private_controller = DARWIN and len(sys.argv) == 3 and sys.argv[1] == '--owned-controller'
    if private_controller:
        assert os.getsid(0) == os.getpid(), 'private session controller required'
        assert all(not os.isatty(fd) for fd in (0, 1, 2)), 'non-TTY controller stdio required'
        # Handlers are installed before releasing an inherited owner interrupt.
        signal.pthread_sigmask(signal.SIG_UNBLOCK, INTERRUPTS)
    elif len(sys.argv) != 2 or sys.platform not in ('linux', 'darwin'):
        raise SystemExit('usage: python3 tests/product/background_mock.py /absolute/path/thin')
    app = str(Path(sys.argv[2] if private_controller else sys.argv[1]).resolve(strict=True))
    if DARWIN and not private_controller:
        run_controller(app)
        return
    assert_title_contract(Screen)
    server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Model)
    if DARWIN:
        server.daemon_threads = False
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    if not DARWIN:
        thread.start()
    url = 'http://127.0.0.1:%d/v1' % server.server_port
    try:
        with tempfile.TemporaryDirectory(prefix='thin-bg-', dir='/tmp') as base:
            run_pty(app, Path(base), url, thread.start if DARWIN else None)
        for line in PASS_LINES:
            print(line)
    finally:
        if DARWIN:
            close_model_server(server, thread)
        else:
            server.shutdown()
            server.server_close()
            thread.join(timeout=5)


if __name__ == '__main__':
    def interrupted(signum, _frame):
        # A runner watchdog's TERM must unwind the owned-process finally blocks.
        raise SystemExit(128 + signum)

    if DARWIN:
        for sig in INTERRUPTS:
            signal.signal(sig, on_controller_interrupt)
        try:
            main()
        except (Exception, KeyboardInterrupt, SystemExit) as error:
            report_safe_failure(error)
            sys.exit(1)
    else:
        signal.signal(signal.SIGTERM, interrupted)
        main()
