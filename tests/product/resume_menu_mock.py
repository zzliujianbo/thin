#!/usr/bin/env python3
"""Real checkpoint/menu acceptance with owned PTYs and a loopback Chat server."""
from contextlib import closing, contextmanager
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
import stat
import struct
import subprocess
import sys
import tempfile
import termios
import threading
import time

from daemon_mock import assert_live_project, children_of, real_users, runtime_sockets, wait_checkpoint, wait_pids_gone
from idle_enter_mock import Screen, FRAME_END, SYNC_BEGIN
from suggestion_fixture import Suggestions

requests = []
errors = []
selected_ids = []
continuation_sessions = []
# Screen is an ASCII VT oracle; Unicode title validity is covered by core tests.
FIRST_TITLE = 'seed-one-user'
FALLBACK_TITLE = 'seed-two-user'
INVALID_ARGUMENT = 'CaSeSeNsItIvE-Slash-Private42'
SEED_COMMANDS = ['/usage', '/settings']
# The shared Screen skips the middle dot, leaving its flanking spaces. These
# loopback accounts have no quota badge. Accept all formatDuration units.
SUMMARY_ROW = re.compile(r'(?:(\d+ files? via file tools) +(?:· +)?)?(\d+ tool calls?)(?: \((\d+ cmds?)\))?'
                         r'(?: +(?:· +)?(\d+ tokens))?'
                         r'(?: +(?:· +)?(\d{4}-\d\d-\d\d \d\d:\d\d))?'
                         r' +(?:· +)?(\d+ms|\d+\.\d{1,2}s|\d+m\d{2}s)')


def saved_stats(stats):
    # Only the local date and time are absent on replay. Keep the duration.
    return stats[:-2] + stats[-1:]


def split_saved_commands(rows):
    """Separate just the labeled section, retaining the surrounding canonical rows."""
    if 'Saved commands:' not in rows:
        return [], rows
    i = rows.index('Saved commands:')
    j = i + 1
    while j < len(rows) and rows[j].startswith('/'):
        j += 1
    return rows[i + 1:j], rows[:i] + rows[j:]


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_GET(self):
        errors.append(AssertionError('unexpected GET'))
        self.send_error(500)

    def do_POST(self):
        try:
            assert self.path == '/v1/chat/completions'
            assert self.headers['Authorization'] == 'Bearer fixture-key'
            size = int(self.headers['Content-Length'])
            assert 0 < size < 524288
            body = json.loads(self.rfile.read(size))
            actual = self.headers.get('x-opencode-session', '')
            assert re.fullmatch(r'[0-9a-f]{32}', actual), 'missing original session ID'
            if self.server.suggestions.reply(self, body):
                return
            requests.append(actual)
            n = len(requests)
            assert n <= 6, 'unexpected model call'
            messages = body['messages']
            tools = body['tools']
            names = [tool['function']['name'] for tool in tools]
            assert names.count('set_session_title') == 0, 'title tool must be removed'
            if n >= 4:
                continuation_sessions.append(actual)
                assert actual == selected_ids[n - 4]
                prefix = 'daemon-' if real_users(body)[0].startswith('daemon-') else ''
                expected = {4: [prefix + FIRST_TITLE, 'continuation-user'],
                            5: [prefix + FALLBACK_TITLE, 'probe-b-user'],
                            6: [prefix + FIRST_TITLE, 'continuation-user', 'return-a-user']}[n]
                assert real_users(body) == expected, 'continue or picker added a synthetic turn'
                wire = json.dumps(messages)
                assert 'Resumed:' not in wire and 'Resumed session ' not in wire and 'prior tools are NOT rerun' not in wire, 'display boundary entered model history'
                assert 'Saved commands:' not in wire and INVALID_ARGUMENT not in wire, 'display-only input entered history'
                assert 'unsolicited-turn' not in wire and f'/resume {selected_ids[1]}' not in wire, 'management input leaked into history'
                if n in (4, 6):
                    assert 'seed-one-user' in wire and 'seed-one-answer' in wire
                    assert 'continuation-user' in wire
                    if n == 6:
                        assert 'continuation-answer' in wire and 'return-a-user' in wire
                    assert 'resume-side-effect' in wire and 'seed-two-user' not in wire
                    assert any(m.get('role') == 'tool' for m in messages)
                    calls = [c for m in messages for c in m.get('tool_calls', [])]
                    assert sum(c['function']['name'] == 'bash' for c in calls) == 1
                    assert sum(m.get('role') == 'tool' and m.get('tool_call_id') == 'resume-tool' for m in messages) == 1
                else:
                    assert 'seed-two-user' in wire and 'seed-two-answer' in wire
                    assert 'probe-b-user' in wire and 'seed-one-user' not in wire
            if n == 1:
                delta = {'role': 'assistant', 'tool_calls': [
                    {'index': 0, 'id': 'resume-tool', 'type': 'function', 'function': {'name': 'bash', 'arguments': json.dumps({'command': 'printf once >> resume-side-effect'})}},
                ]}
                finish = 'tool_calls'
            else:
                delta = {'content': {2: 'seed-one-answer', 3: 'seed-two-answer', 4: 'continuation-answer',
                                     5: 'probe-b-answer', 6: 'return-a-answer'}[n]}
                finish = 'stop'
                self.server.suggestions.complete(body)
            self.send_response(200)
            self.send_header('Content-Type', 'text/event-stream')
            self.end_headers()
            for event in ({'choices': [{'index': 0, 'delta': delta, 'finish_reason': None}]},
                          {'choices': [{'index': 0, 'delta': {}, 'finish_reason': finish}], 'usage': {'prompt_tokens': 100, 'completion_tokens': 5, 'total_tokens': 105}}):
                self.wfile.write(('data: ' + json.dumps(event) + '\n\n').encode())
            self.wfile.write(b'data: [DONE]\n\n')
        except Exception as exc:
            errors.append(exc)
            if not self.wfile.closed:
                try:
                    self.send_error(500)
                except OSError:
                    pass


class Terminal:
    def __init__(self, app, home, project, runtime, *, args=(), home_literal=None, columns=120):
        self.master, self.slave = pty.openpty()
        fcntl.ioctl(self.slave, termios.TIOCSWINSZ, struct.pack('HHHH', 24, columns, 0, 0))
        self.screen = Screen(columns, project.name)
        self.restores = []
        self.data = bytearray()
        self.pending = b''
        def setup():
            os.setsid()
            fcntl.ioctl(0, termios.TIOCSCTTY, 0)
        self.child = subprocess.Popen([app, *args], cwd=project,
            stdin=self.slave, stdout=self.slave, stderr=self.slave, preexec_fn=setup,
            env={'PATH': '/usr/bin:/bin', 'HOME': home_literal or str(home), 'XDG_RUNTIME_DIR': str(runtime),
                 'LANG': 'C.UTF-8', 'TZ': 'EST5EDT,M3.2.0,M11.1.0', 'TERM': 'xterm-256color', 'THIN_FIXTURE_KEY': 'fixture-key',
                 'NO_PROXY': '*', 'no_proxy': '*'})

    def lines(self):
        return self.screen.history + [''.join(row) for row in self.screen.grid]

    def body_rows(self):
        # Only use with an idle/empty editor: exclude the composer, hints and
        # overlays. A completed native scrollback row is still transcript.
        return [row.strip() for row in self.screen.history +
                [''.join(row) for row in self.screen.grid[:self.screen.row]] if row.strip()]

    def restored(self, mark, title, answer, phase, *, commands=None):
        caption = f'Resumed: {title}'
        self.restores.append(caption)

        def ready():
            if not self.idle() or caption.encode() not in self.data[mark:]:
                return False
            rows = [row.strip() for row in self.lines()]  # Includes native scrollback.
            if [r for r in rows if r.startswith(('Resumed:', 'Resumed session '))] != self.restores:
                return False
            start = max(i for i, row in enumerate(rows) if row == caption)
            history = rows[start + 1:]
            # The title is also the first user prompt. Require the separate
            # message row, not that substring inside the boundary or picker.
            saved, content = split_saved_commands([r for r in history if r])
            return ((commands is None or saved == commands) and
                    content[:1] == [title] and answer in content and
                    not any('prior tools are NOT rerun' in r for r in history))

        self.pump(ready, f'{phase} identified boundary then complete target history')

    def wait_stats(self, answer, *, live=False):
        def summaries():
            rows = self.body_rows()
            if answer not in rows:
                return []
            return [m.groups() for row in rows[rows.index(answer) + 1:] if (m := SUMMARY_ROW.fullmatch(row))]

        self.pump(lambda: self.idle() and summaries(), f'{answer} completion statistics')
        stats, = summaries()
        assert bool(stats[-2]) == live, (answer, stats)
        return saved_stats(stats)

    def live_turn(self, user, answer, tools):
        # Capture the original finished row, not a clock sampled by the test.
        stats = self.wait_stats(answer, live=True)
        assert stats[:2] == (None, f'{tools} tool call' + ('' if tools == 1 else 's')), (answer, stats)
        assert stats[2] == ('1 cmd' if tools else None), (answer, stats)
        return user, answer, stats

    def assert_turns(self, turns):
        # Filter unrelated display rows, not extra statistics. Keeping the
        # user/answer delimiters detects missing, duplicated and misplaced rows
        # even when adjacent prompts happen to have identical statistics.
        rows = [row.strip() for row in self.lines()]
        if self.restores:
            start = max(i for i, row in enumerate(rows) if row == self.restores[-1])
            rows = rows[start + 1:]
        markers = {text for user, answer, _ in turns for text in (user, answer)}
        actual = []
        for row in rows:
            if row in markers:
                actual.append(row)
            elif re.match(r'\d+ (?:files? via file tools|tool calls?)\b', row):
                match = SUMMARY_ROW.fullmatch(row)
                assert match, f'incomplete completion statistics: {row!r}'
                actual.append(saved_stats(match.groups()))
        expected = [part for turn in turns for part in turn]
        assert actual == expected, (actual, expected)

    def send(self, data):
        os.write(self.master, data)

    def pump(self, predicate, phase, *, deadline=None):
        if deadline is None:
            deadline = time.monotonic() + 15
        while time.monotonic() < deadline:
            if errors:
                raise errors[0]
            if predicate():
                return
            readable, _, _ = select.select([self.master], [], [], .05)
            if readable:
                try:
                    data = os.read(self.master, 65536)
                except OSError as exc:
                    if exc.errno != errno.EIO:
                        raise
                    data = b''
                self.data.extend(data)
                assert len(self.data) < 2 * 1024 * 1024
                # Respond to the terminal's cursor position query, including split reads.
                self.pending += data
                query = b'\x1b[6n'
                while query in self.pending:
                    before, self.pending = self.pending.split(query, 1)
                    self.screen.feed(before)
                    self.send(f'\x1b[{self.screen.row + 1};{self.screen.col + 1}R'.encode())
                keep = max((n for n in range(1, len(query)) if self.pending.endswith(query[:n])), default=0)
                self.screen.feed(self.pending[:-keep] if keep else self.pending)
                self.pending = self.pending[-keep:] if keep else b''
            if self.child.poll() is not None and not predicate():
                tail = bytes(self.data[-320:]).replace(b'fixture-key', b'[redacted]')
                raise AssertionError(f'{phase}: PTY exited prematurely (code={self.child.returncode}, tail={tail!r})')
        editor = self.screen.editor_tail()[:120].replace('fixture-key', '[redacted]')
        screen = [''.join(row).rstrip()[:120].replace('fixture-key', '[redacted]')
                  for row in self.screen.grid if ''.join(row).strip()][-8:]
        raise AssertionError(f'{phase}: PTY phase timed out (POST={len(requests)}, '
                             f'cursor={self.screen.row},{self.screen.col}, '
                             f'frame_complete={self.data.endswith(FRAME_END)}, editor={editor!r}, '
                             f'screen={screen!r})')

    def idle(self):
        return self.data.endswith(FRAME_END) and self.screen.idle(clear_below=True)

    def close(self):
        try:
            if self.child.poll() is None:
                try:
                    os.killpg(self.child.pid, signal.SIGTERM)
                except ProcessLookupError:
                    pass
                try:
                    self.child.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    try:
                        os.killpg(self.child.pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
                    self.child.wait(timeout=3)
        finally:
            os.close(self.master)
            os.close(self.slave)


def read_title(sessions, session_id):
    path = sessions / f'{session_id}.title'
    info = path.lstat()
    assert stat.S_ISREG(info.st_mode) and not stat.S_ISLNK(info.st_mode)
    assert stat.S_IMODE(info.st_mode) == 0o600
    assert 0 < info.st_size <= 256
    assert (sessions / f'{session_id}.session').is_file()
    return path.read_bytes().decode('utf-8')


def seed_commands(term, ledger):
    # Submit real commands, wait for each modal, then dismiss it. Only the
    # separate transcript row in the settled empty-editor view counts.
    for index, (label, panel) in enumerate(zip(SEED_COMMANDS, ('Total: ', '> Auto compaction'))):
        mark = len(term.data)
        term.send((label + '\r').encode())
        term.pump(lambda: term.data.endswith(FRAME_END) and term.data.rfind(SYNC_BEGIN) >= mark and
                  any(panel in ''.join(row) for row in term.screen.grid), f'{label} panel opened')
        mark = len(term.data)
        term.send(b'\x1b')
        term.pump(lambda: term.idle() and term.data.rfind(SYNC_BEGIN) >= mark and
                  [r for r in term.body_rows() if r in SEED_COMMANDS] == SEED_COMMANDS[:index + 1],
                  f'{label} persisted in live transcript after panel closed')
    before_invalid = ledger.read_bytes()
    mark = len(term.data)
    term.send(f'/settings {INVALID_ARGUMENT}\r'.encode())
    term.pump(lambda: term.data.endswith(FRAME_END) and
              term.screen.editor_tail().endswith(f'/settings {INVALID_ARGUMENT}') and
              b'Usage: /settings' in term.data[mark:], 'invalid argument rejected, draft stays editable')
    term.send(b'\x15')  # Clear the retained draft before the next independent action.
    term.pump(term.idle, 'rejected draft cleared')
    assert before_invalid and ledger.read_bytes() == before_invalid, 'invalid argument changed opaque ledger'


def seed(app, home, project, runtime, title, answer, owner, tools):
    with closing(Terminal(app, home, project, runtime)) as term:
        term.pump(term.idle, f'{title} startup')
        before = len(requests)
        term.send((title + '\r').encode())
        turn = term.live_turn(title, answer, tools)
        ident = wait_checkpoint(project, title).stem
        assert requests[before:] and set(requests[before:]) == {ident}, 'seed header/checkpoint mismatch'
        assert_live_project(home, project, ident, owner)
        if title == FIRST_TITLE:
            seed_commands(term, project / '.thin/sessions' / f'{ident}.commands')
        term.send(b'\x04')
        term.pump(lambda: term.child.poll() is not None, f'{title} exit')
        assert term.child.wait() == 0
    assert read_title(project / '.thin/sessions', ident) == title
    return ident, turn


def foreground_picker(term, phase, attached_title=None):
    """Read the two candidate rows, not matching user prompts in the transcript."""
    def rows():
        found = []
        for row in term.screen.grid:
            match = re.fullmatch(r'(> |  )(\S+)(  Attached)?  project  (\d{4}-\d\d-\d\d \d\d:\d\d)', ''.join(row).rstrip())
            if match:
                marker, title, attached, stamp = match.groups()
                if bool(attached) == (title == attached_title):
                    found.append((marker, title, stamp))
        return found

    mark = len(term.data)
    term.send(b'/resume\r')
    term.pump(lambda: term.data.endswith(FRAME_END) and term.data.rfind(SYNC_BEGIN) >= mark and
              {row[1] for row in rows()} == {FIRST_TITLE, FALLBACK_TITLE}, f'{phase} fresh picker frame')
    first, second = rows()
    assert (first[0], second[0]) == ('> ', '  '), f'{phase}: default is not the first row'
    return first, second


def select_foreground(term, title, rows, phase, attached_title=None):
    first, second = rows
    if first[1] != title:
        assert second[1] == title
        mark = len(term.data)
        term.send(b'\x1b[B')
        badge = '  Attached' if title == attached_title else ''
        selected = f'> {title}{badge}  project  {second[2]}'
        term.pump(lambda: term.data.endswith(FRAME_END) and term.data.rfind(SYNC_BEGIN) >= mark and
                  any(''.join(row).rstrip() == selected for row in term.screen.grid),
                  f'{phase} Down selection fresh complete frame')
    mark = len(term.data)
    term.send(b'\r')  # its own read, after the full frame showing this target
    return mark


def main(app):
    server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler)
    server.suggestions = Suggestions()
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        with tempfile.TemporaryDirectory(prefix='thin-resume-menu-', dir='/tmp') as tmp:
            home, project, runtime = (Path(tmp) / n for n in ('home', 'project', 'r'))
            (home / '.thin').mkdir(parents=True)
            project.mkdir()
            runtime.mkdir(mode=0o700)
            # Only our loopback URL has credentials, so it cannot claim any
            # official metadata source. Keep rejecting unexpected GETs.
            config = {'llm': {'default': 'local/fixture-model',
                      'providers': {'local': {'kind': 'opencode_zen', 'base_url': f'http://127.0.0.1:{server.server_port}/v1',
                      'api_key_env': 'THIN_FIXTURE_KEY', 'models': {'fixture-model': {'protocol': 'chat', 'context_tokens': 32768}}}}}}
            config_path = home / '.thin/config.json'
            config_path.write_text(json.dumps(config))
            config_path.chmod(0o600)
            sessions = project / '.thin/sessions'
            foreground = [seed(app, home, project, runtime, title, answer, 'foreground', tools)
                          for title, answer, tools in ((FIRST_TITLE, 'seed-one-answer', 1),
                                                       (FALLBACK_TITLE, 'seed-two-answer', 0))]
            ids = [ident for ident, _ in foreground]
            a_turns = [foreground[0][1]]
            assert {p.stem for p in sessions.glob('*.session')} == set(ids) and len(set(ids)) == 2
            assert len(requests) == 3
            selected_ids[:] = [ids[0], ids[1], ids[0]]
            assert read_title(sessions, ids[0]) == FIRST_TITLE
            assert read_title(sessions, ids[1]) == FALLBACK_TITLE
            titles_before = {i: (sessions / f'{i}.title').read_bytes() for i in ids}
            ledger = sessions / f'{ids[0]}.commands'
            ledger_before = ledger.read_bytes()  # Opaque display-only format; do not parse.
            assert ledger_before and INVALID_ARGUMENT.lower().encode() not in ledger_before.lower()
            assert b'fixture-key' not in ledger_before
            marker = project / 'resume-side-effect'
            assert marker.read_text() == 'once'
            term = Terminal(app, home, project, runtime)
            try:
                term.pump(term.idle, 'fresh launcher startup composer')
                # Both seed owners have exited. Exercise both orders 1 ms apart
                # in the same displayed local minute, in winter and summer.
                def seed_order(newer, seconds=946684800):
                    for ident in ids:
                        ns = seconds * 1_000_000_000 + (1_000_000 if ident == newer else 0)
                        os.utime(sessions / f'{ident}.session', ns=(ns, ns))

                seed_order(ids[1])
                rows = foreground_picker(term, 'first resume')
                assert [(label, stamp) for _, label, stamp in rows] == [
                    (FALLBACK_TITLE, '1999-12-31 19:00'), (FIRST_TITLE, '1999-12-31 19:00')]
                assert not any(session_id in line for session_id in ids for line in term.lines())
                mark = len(term.data)
                term.send(b'\x1b')
                term.pump(lambda: len(term.data) > mark and term.idle() and
                          not any(FIRST_TITLE in ''.join(row) for row in term.screen.grid),
                          'Escape returns to current composer')
                assert len(requests) == 3
                seed_order(ids[0], 962409600)  # 2000-07-01 00:00 UTC
                rows = foreground_picker(term, 'reopened resume')
                assert [(label, stamp) for _, label, stamp in rows] == [
                    (FIRST_TITLE, '2000-06-30 20:00'), (FALLBACK_TITLE, '2000-06-30 20:00')]
                mark = select_foreground(term, FIRST_TITLE, rows, 'default seeded checkpoint')
                term.restored(mark, FIRST_TITLE, 'seed-one-answer', 'default seeded checkpoint',
                              commands=SEED_COMMANDS)
                assert INVALID_ARGUMENT.encode() not in term.data[mark:], 'raw argument surfaced on cold restore'
                assert ledger.read_bytes() == ledger_before, 'restore recorded/executed the saved commands again'
                assert len(requests) == 3 and marker.read_text() == 'once'

                term.wait_stats('seed-one-answer')
                # Close the picker-restored standalone owner. Continue directly
                # into that saved A: B is valid but older, and a still newer
                # zero-byte .session is not a checkpoint. No live mtime race.
                term.send(b'\x04')
                term.pump(lambda: term.child.poll() is not None, 'first restored foreground exit')
                assert term.child.wait() == 0
                term.assert_turns(a_turns)
                seed_order(ids[0])
                empty = sessions / ('f' * 32 + '.session')
                with empty.open('xb'):
                    pass
                empty.chmod(0o600)
                server.suggestions = Suggestions()  # No seed owner remains to issue a post-turn request.
                previous = term
                term = Terminal(app, home, project, runtime, args=('-c',))
                previous.close()
                term.pump(lambda: term.idle() and any('seed-one-answer' in line for line in term.lines()),
                          'short continue restores latest nonempty foreground checkpoint')
                assert not any('seed-two-answer' in line for line in term.lines())
                assert len(requests) == 3 and marker.read_text() == 'once'
                empty.unlink()
                # An available older B must not be chosen in place of occupied A.
                # The next explicit continuation below also proves no takeover:
                # A's first console still submits with its original ID and history.
                with closing(Terminal(app, home, project, runtime, args=('--continue',))) as refused:
                    refused.pump(lambda: b'Session is already in use.' in refused.data and
                                 refused.child.poll() is not None, 'occupied latest foreground A')
                    assert refused.child.wait() > 0 and SYNC_BEGIN not in refused.data
                assert len(requests) == 3 and marker.read_text() == 'once'
                # A second foreground launcher observes A's actual controller,
                # not its own cached view; A must still submit below without takeover.
                with closing(Terminal(app, home, project, runtime)) as observer:
                    observer.pump(observer.idle, 'independent foreground observer ready')
                    foreground_picker(observer, 'independent foreground observation', FIRST_TITLE)
                    mark = len(observer.data); observer.send(b'\x04')
                    observer.pump(lambda: observer.data.rfind(SYNC_BEGIN) >= mark and observer.idle() and
                                  all(FIRST_TITLE not in ''.join(row) for row in observer.screen.grid), 'observer dismissed picker')
                    rows = foreground_picker(observer, 'retry occupied session', FIRST_TITLE)
                    mark = select_foreground(observer, FIRST_TITLE, rows, 'occupied session', FIRST_TITLE)
                    observer.pump(lambda: observer.idle() and b'Session open in another terminal' in observer.data[mark:],
                                  'occupied foreground session refused')
                    lines = observer.body_rows()
                    commands = [i for i, line in enumerate(lines) if line == '/resume']
                    welcome = [i for i, line in enumerate(lines) if 'Welcome back' in line]
                    refusal = [i for i, line in enumerate(lines) if 'Session open in another terminal' in line]
                    assert len(welcome) == len(refusal) == 1 and len(commands) == 2, lines
                    assert welcome[0] < commands[0] < commands[1] < refusal[0], lines
                    observer.send(b'\x04')
                    observer.pump(lambda: observer.child.poll() is not None, 'independent foreground observer exit')
                    assert observer.child.wait() == 0
                assert len(requests) == 3

                def usage(total, inputs, outputs):
                    mark = len(term.data)
                    term.send(b'/usage\r')
                    def rows():
                        return [''.join(row).rstrip(' ') for row in term.screen.grid]
                    counters = {f'Total: {total}', f'Input: {inputs}', f'Output: {outputs}'}
                    term.pump(lambda: term.data.rfind(SYNC_BEGIN) >= mark and term.data.endswith(FRAME_END) and counters <= set(rows()),
                              'usage shows exact stored session counters without replay')
                    context, = [line for line in rows() if line.startswith('Context')]
                    match = re.fullmatch(r'Context \((estimated|reported)\): (\d+)\.(\d)% \((\d+)/32768 tokens\)', context)
                    assert match and int(match[2]) * 10 + int(match[3]) == (int(match[4]) * 1000 + 16384) // 32768
                    term.send(b'\x1b')
                    term.pump(lambda: term.idle() and counters.isdisjoint(rows()), 'usage closed')
                usage(210, 200, 10)  # A: two main requests; B's 105 is not part of A.
                term.send(b'continuation-user\r')
                a_turns.append(term.live_turn('continuation-user', 'continuation-answer', 0))
                term.assert_turns(a_turns)
                assert len(requests) == 4 and marker.read_text() == 'once'
                assert {i: (sessions / f'{i}.title').read_bytes() for i in ids} == titles_before

                # The idle composer is not a checkpoint-write fence (e.g. late
                # suggestion usage). Select by the actual fresh row while live.
                attached_title = FIRST_TITLE
                def resume(index, phase, *, current=False, default=None):
                    nonlocal attached_title
                    title = (FIRST_TITLE, FALLBACK_TITLE)[index]
                    rows = foreground_picker(term, phase, attached_title)
                    if default is not None:
                        assert rows[0][1] == default, (phase, rows)
                    mark = select_foreground(term, title, rows, phase, attached_title)
                    if current:
                        term.pump(lambda: b'Already attached' in term.data[mark:] and term.idle() and
                                  not any(''.join(row).lstrip().startswith(f'> {title}') for row in term.screen.grid),
                                  f'{phase} result and menu closed')
                        assert b'Resumed:' not in term.data[mark:] and b'Resumed session ' not in term.data[mark:]
                    else:
                        term.restored(mark, title, ('seed-one-answer', 'seed-two-answer')[index], phase)
                        attached_title = title

                a_record, = (home / '.thin/session-index').glob(f'*/{ids[0]}.json')
                a_pid = json.loads(a_record.read_bytes())['pid']
                assert a_pid in children_of(term.child.pid)
                resume(0, 'same-current no-op', current=True, default=FIRST_TITLE)
                assert len(requests) == 4 and marker.read_text() == 'once'
                resume(1, 'switch to B', default=FIRST_TITLE)
                assert len(requests) == 4 and marker.read_text() == 'once'
                term.send(b'probe-b-user\r')
                probe = term.live_turn('probe-b-user', 'probe-b-answer', 0)
                term.assert_turns([foreground[1][1], probe])
                assert len(requests) == 5 and marker.read_text() == 'once'
                resume(0, 'return to live A')
                assert json.loads(a_record.read_bytes())['pid'] == a_pid and a_pid in children_of(term.child.pid), 'A was recreated'
                usage(315, 300, 15)  # Reattachment itself did not add tokens.
                assert len(requests) == 5 and marker.read_text() == 'once'
                term.send(b'return-a-user\r')
                a_turns.append(term.live_turn('return-a-user', 'return-a-answer', 0))
                term.assert_turns(a_turns)
                # Three seed POSTs and exactly three explicit continuation POSTs;
                # switching, listing and same-current no-op never infer.
                assert len(requests) == 6 and continuation_sessions == selected_ids
                assert marker.read_text() == 'once'
                assert {i: (sessions / f'{i}.title').read_bytes() for i in ids} == titles_before
                term.send(b'\x04')
                term.pump(lambda: term.child.poll() is not None, 'restored launcher clean exit')
                assert term.child.wait() == 0
                wait_pids_gone({a_pid})  # The later -c comparison must read the saved three-turn history.
                assert {i: (sessions / f'{i}.title').read_bytes() for i in ids} == titles_before
            finally:
                term.close()
            other = Path(tmp) / 'other-project'
            other.mkdir(mode=0o700)
            # Same HOME/index, different cwd: the two genuine foreground saves
            # above are visible in their own cwd but not from this empty one.
            with closing(Terminal(app, home, other, runtime)) as term:
                term.pump(term.idle, 'foreign foreground startup')
                mark = len(term.data)
                term.send(b'/resume\r')
                term.pump(lambda: b'No saved sessions' in term.data[mark:] and term.idle(),
                          'empty foreground cwd excludes both foreign checkpoints')
                term.send(b'\x04')
                term.pump(lambda: term.child.poll() is not None, 'empty foreground exit')
                assert term.child.wait() == 0 and len(requests) == 6
            server.suggestions = Suggestions()  # New owners, no outstanding foreground work.
            daemon_roundtrip(app, home, project, other, runtime, ids, a_turns, server)
            assert marker.read_text() == 'once'
            assert {i: (sessions / f'{i}.title').read_bytes() for i in ids} == titles_before
    finally:
        server.shutdown()
        server.server_close()
        thread.join(timeout=3)
    assert not errors, 'resume-menu mock recorded an unexpected HTTP or handler failure'
    print('PASS resume-menu: foreground/daemon continue and picker, original A-B-A IDs, no replay, six main POSTs and zero GETs each')


@contextmanager
def owned_daemon(app, home, runtime):
    env = {'PATH': '/usr/bin:/bin', 'HOME': str(home) + '/', 'XDG_RUNTIME_DIR': str(runtime),
           'LANG': 'C.UTF-8', 'TERM': 'xterm-256color', 'THIN_FIXTURE_KEY': 'fixture-key',
           'NO_PROXY': '*', 'no_proxy': '*'}
    control = runtime / 'thin/daemon.sock'
    daemon = subprocess.Popen([app, '--daemon'], cwd=home, env=env, start_new_session=True,
                              stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        deadline = time.monotonic() + 15
        while time.monotonic() < deadline:
            assert daemon.poll() is None, 'owned daemon exited before becoming ready'
            with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as probe:
                probe.settimeout(.3)
                try:
                    probe.connect(str(control))
                except (FileNotFoundError, ConnectionRefusedError):
                    time.sleep(.02)
                    continue
                creds = probe.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, struct.calcsize('3i'))
                assert struct.unpack('3i', creds)[0] == daemon.pid, 'wrong daemon at control endpoint'
                break
        else:
            raise AssertionError('owned daemon never accepted connections')
        yield daemon.pid
        assert daemon.poll() is None, 'owned daemon exited unexpectedly'
    finally:
        if daemon.poll() is None:
            workers = children_of(daemon.pid)
            daemon.terminate()
            try:
                code = daemon.wait(timeout=30)
            except subprocess.TimeoutExpired:
                daemon.kill()
                daemon.wait(timeout=3)
                raise
            assert code in (0, -signal.SIGTERM, 128 + signal.SIGTERM)
            wait_pids_gone(workers)
            assert not runtime_sockets(runtime), 'old runtime still contains sockets'


def daemon_roundtrip(app, home, project, other, runtime, foreground_ids, foreground_turns, server):
    requests.clear()
    selected_ids.clear()
    continuation_sessions.clear()
    titles = ('daemon-' + FIRST_TITLE, 'daemon-' + FALLBACK_TITLE)
    all_titles = (*titles, FIRST_TITLE, FALLBACK_TITLE)
    marker = other / 'resume-side-effect'
    home_literal = str(home) + '/'

    def select(term, index, phase):
        # Wait for the actual popup, not titles in scrollback. A checkpoint-less
        # live worker may also have a (short-ID) row; don't assume default order.
        def lines():
            return [''.join(row).strip() for row in term.screen.grid]

        def candidate(line):
            return line.removeprefix('> ').partition(' ')[0]

        def selection():
            for line in lines():
                if line.startswith('> '):
                    label = candidate(line)
                    if label in all_titles or re.fullmatch(r'[0-9a-f]{8}', label):
                        return label
            return None

        mark = len(term.data)
        term.send(b'/resume\r')
        term.pump(lambda: term.data.endswith(FRAME_END) and term.data.rfind(SYNC_BEGIN) >= mark and
                  selection() is not None and
                  all(any(candidate(line) == title and line.removeprefix('> ') != title
                          for line in lines()) for title in all_titles),
                  f'{phase} fresh picker frame')
        rows = lines()
        for title, cwd in zip(all_titles, (*projects, project, project)):
            row, = [line for line in rows if candidate(line) == title and line.removeprefix('> ') != title]
            # The time column may clip; require an unambiguous project on this very row.
            assert re.search(r'(?<![\w.-])' + re.escape(cwd.name) + r'(?![\w.-])', row), (phase, row)
        seen = set()
        while selection() != all_titles[index]:
            previous = selection()
            assert previous and previous not in seen, f'{phase}: could not select {all_titles[index]}'
            seen.add(previous)
            mark = len(term.data)
            term.send(b'\x1b[B')
            term.pump(lambda: term.data.endswith(FRAME_END) and term.data.rfind(SYNC_BEGIN) >= mark and
                      selection() not in (None, previous), f'{phase} Down selection')
        mark = len(term.data)
        term.send(b'\r')
        term.restored(mark, all_titles[index], ('seed-one-answer', 'seed-two-answer')[index % 2], phase)
        target = projects[index] if index < 2 else project
        assert term.data.rsplit(b'\x1b]2;', 1)[-1].split(b'\x07', 1)[0] == os.fsencode(target.name), phase

    # Keep the genuine foreground checkpoints in the same HOME/index. B even
    # shares their project, so filtering on the project alone cannot pass.
    with owned_daemon(app, home, runtime) as first_pid:
        projects = (other, project)
        seeded = [seed(app, home, cwd, runtime, title, answer, 'daemon', tools) for cwd, title, answer, tools in
                  zip(projects, titles, ('seed-one-answer', 'seed-two-answer'), (1, 0))]
        ids = [ident for ident, _ in seeded]
        a_turns, b_turns = [seeded[0][1]], [seeded[1][1]]
        assert len(set(ids + foreground_ids)) == 4
        checkpoints = [cwd / '.thin/sessions' / f'{ident}.session' for cwd, ident in zip(projects, ids)]
        selected_ids[:] = [ids[0], ids[1], ids[0]]
        with closing(Terminal(app, home, project, runtime, home_literal=home_literal)) as term:
            term.pump(term.idle, 'warm daemon launcher ready')
            assert b'\x1b]2;' + os.fsencode(project.name) + b'\x07' in term.data
            select(term, 0, 'warm cross-project A')
            term.wait_stats('seed-one-answer')
            term.send(b'\x04')
            term.pump(lambda: term.child.poll() is not None, 'warm launcher exit')
            assert term.child.wait() == 0
            # Exit seals this one-turn transcript; do not pass just because the
            # first copy was visible before a later frame painted the second.
            term.assert_turns(a_turns)
        records = [next((home / '.thin/session-index').glob(f'*/{ident}.json')) for ident in ids]
        owners = {json.loads(path.read_bytes())['pid'] for path in records}
        assert len(owners) == 2 and owners <= children_of(first_pid), 'old owners not live before restart'
        assert len(requests) == 3 and marker.read_text() == 'once'

    wait_pids_gone(owners | {first_pid})
    server.suggestions = Suggestions()  # Cold restores are not new completed turns.
    # Reboot-style restart: keep HOME, index and projects, not the runtime root.
    cold_runtime = runtime.with_name('r-cold')
    cold_runtime.mkdir(mode=0o700)
    with owned_daemon(app, home, cold_runtime) as second_pid:
        assert second_pid != first_pid
        # Mixed histories from an earlier runtime. Continue imports exactly
        # the newest checkpoint. The other foreground entry stays untouched.
        paths = [project / '.thin/sessions' / (i + '.session') for i in foreground_ids]

        def newest(target):
            for path in [*paths, checkpoints[1]]:
                ns = 946684800_000_000_000 + (1_000_000 if path == target else 0)
                os.utime(path, ns=(ns, ns))

        newest(paths[0])
        with closing(Terminal(app, home, project, cold_runtime, args=('-c',))) as local:
            local.wait_stats('return-a-answer')
            assert_live_project(home, project, foreground_ids[0], 'daemon')
            assert len(children_of(second_pid)) == 1 and len(requests) == 3
            assert (project / 'resume-side-effect').read_text() == 'once'
            local.send(b'\x04')
            local.pump(lambda: local.child.poll() is not None, 'imported continue exit')
            assert local.child.wait() == 0
            local.assert_turns(foreground_turns)
        assert_live_project(home, project, foreground_ids[0], 'daemon')
        with closing(Terminal(app, home, other, cold_runtime)) as picker:
            picker.pump(picker.idle, 'cross-project import ready')
            select(picker, 3, 'import foreground B')
            picker.wait_stats('probe-b-answer')
            assert_live_project(home, project, foreground_ids[1], 'daemon')
            assert len(children_of(second_pid)) == 2 and len(requests) == 3
            picker.send(b'\x04')
            picker.pump(lambda: picker.child.poll() is not None, 'imported picker exit')
            assert picker.child.wait() == 0
        newest(checkpoints[1])
        with closing(Terminal(app, home, project, cold_runtime, home_literal=home_literal)) as term:
            term.pump(term.idle, 'cold daemon launcher ready')
            select(term, 0, 'cold cross-project A')
            # Neither retired shortcut may switch away from A or submit a turn.
            # The next POST independently checks A's original session ID and history.
            for command, notice in ((f'/resume {ids[1]}', b'Usage: /resume'),
                                    ('/new unsolicited-turn', b'Usage: /new')):
                mark = len(term.data)
                term.send((command + '\r').encode())
                term.pump(lambda: notice in term.data[mark:] and term.idle(), f'{notice.decode()} rejection')
            assert len(requests) == 3 and marker.read_text() == 'once'
            term.send(b'continuation-user\r')
            a_turns.append(term.live_turn('continuation-user', 'continuation-answer', 0))
            term.assert_turns(a_turns)  # The seed row came from the terminated daemon, before this live turn.
            # Both original daemon workers were reaped. Continue in B's directory;
            # A was just used and is newer globally but is out of scope.
            with closing(Terminal(app, home, project, cold_runtime, args=('--continue',))) as cold:
                cold.wait_stats('seed-two-answer')
                assert any(titles[1] in row for row in cold.lines()), 'restored the foreground B lookalike'
                assert json.loads(records[1].read_bytes())['pid'] in children_of(second_pid)
                assert len(requests) == 4 and marker.read_text() == 'once'
                cold.send(b'\x04')
                cold.pump(lambda: cold.child.poll() is not None, 'cold continue exit')
                assert cold.child.wait() == 0
                cold.assert_turns(b_turns)
            select(term, 1, 'switch to continued B')
            assert len(requests) == 4 and marker.read_text() == 'once'
            term.send(b'probe-b-user\r')
            term.pump(lambda: any('probe-b-answer' in line for line in term.lines()) and term.idle(), 'trailing-HOME B continuation')
            select(term, 0, 'live return to cross-project A')
            assert len(requests) == 5 and marker.read_text() == 'once'
            term.send(b'return-a-user\r')
            a_turns.append(term.live_turn('return-a-user', 'return-a-answer', 0))
            term.assert_turns(a_turns)
            assert len(requests) == 6 and continuation_sessions == selected_ids
            assert marker.read_text() == 'once'
            for cwd, path in zip(projects, checkpoints):
                assert_live_project(home, cwd, path.stem, 'daemon')
            mark = len(term.data)
            term.send(b'/new\r')
            term.pump(lambda: b'New session; previous session keeps running' in term.data[mark:] and term.idle(),
                      'empty new session ready')
            term.send(b'\x04')
            term.pump(lambda: term.child.poll() is not None, 'trailing-HOME connect exit')
            assert len(requests) == 6, '/new must not send an implicit prompt'
            assert term.child.wait() == 0
        # Reattach to the mixed history: one checkpoint turn and two live turns.
        with closing(Terminal(app, home, project, cold_runtime, home_literal=home_literal)) as term:
            term.pump(term.idle, 'two-turn history launcher ready')
            select(term, 0, 'reopen two-turn live A')
            term.wait_stats('return-a-answer')
            term.send(b'\x04')
            term.pump(lambda: term.child.poll() is not None, 'two-turn history exit')
            assert term.child.wait() == 0
            term.assert_turns(a_turns)
    # Once the service is gone, the very same imported history is usable
    # locally again. No checkpoint copy and no new inference.
    newest(paths[0])
    with closing(Terminal(app, home, project, cold_runtime, args=('-c',))) as local:
        local.wait_stats('return-a-answer')
        assert_live_project(home, project, foreground_ids[0], 'foreground')
        local.send(b'\x04')
        local.pump(lambda: local.child.poll() is not None, 'standalone return exit')
        assert local.child.wait() == 0
        local.assert_turns(foreground_turns)
    assert len(requests) == 6 and marker.read_text() == 'once'
    for path, title, answer in zip(checkpoints, titles, ('return-a-answer', 'probe-b-answer')):
        assert read_title(path.parent, path.stem) == title
        checkpoint = path.read_bytes()
        assert answer.encode() in checkpoint, 'continuation not saved to original checkpoint'
        assert b'Resumed:' not in checkpoint and b'Resumed session ' not in checkpoint, 'display boundary persisted as history'
    assert not list((home / '.thin/sessions').glob('*.session')), 'HOME was used as a project'
    assert {p.stem for p in checkpoints[0].parent.glob('*.session')} == {ids[0]}
    assert {p.stem for p in checkpoints[1].parent.glob('*.session')} == {*foreground_ids, ids[1]}


if __name__ == '__main__':
    main(os.path.abspath(sys.argv[1]))
