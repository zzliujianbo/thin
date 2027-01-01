#!/usr/bin/env python3
"""Owned daemon/session acceptance: daemon process, PTY clients, offline approval.

Build interface: python3 tests/product/daemon_mock.py /absolute/path/thin
Focused project-routing case: python3 tests/product/daemon_mock.py --cd /absolute/path/thin

Everything here is an owned fixture, never a stub of the product:

* a temporary HOME/projects/XDG_RUNTIME_DIR tree (0700) created by this script,
* literal 127.0.0.1 Chat/SSE servers whose responses are gated by this script,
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
from functools import lru_cache
import hashlib
import json
import os
from pathlib import Path
import pty
import re
import select
import shlex
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
from composer_fixture import SPINNERS, empty_at
from pty_title import assert_title_contract

# Other product fixtures also import these helpers from this entry point.
from daemon_fixture import (
    APPROVAL_ANSWER, APPROVAL_PROMPT, CONTEXT_PREFIX, CONTROLLER_ANSWER, CONTROLLER_PROMPT,
    CONTROLLER_TIMEOUT, Case, Child, DETACH_ANSWER, DETACH_PROMPT, KEY, MODEL, ModelFixture,
    SERVICE_ANSWER, SERVICE_MARKER, SERVICE_PROMPT, SERVICE_SCRIPT, SERVICE_SOURCE,
    SERVICE_STOP_DELAY, Screen, annotate, assert_live_project, assert_no_live_endpoint,
    assert_no_tcp_listener, assert_private_sessions, assert_screen_idle_contract,
    assert_service_gone_now, checkpoint_contains, children_of, kill_service_if_alive,
    message_text, real_users, runtime_sockets, session_files, session_id, stop_daemon,
    text_answer, tool_call, tool_history, wait_checkpoint, wait_daemon_socket,
    wait_pids_gone, wait_service_gone, wait_service_ready, wait_sessions, write_config,
)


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


def case_invalid_arguments_after_switch(app, base):
    """Keep committed tool history across providers, discard a malformed batch atomically."""
    case = Case(app, base, 'invalid-arguments')
    project = case.workspace.root / 'project'
    project.mkdir(mode=0o700)
    prompt, question = 'first-provider-task', 'explain-admin-error'

    def first(model, state, body):
        assert real_users(body) == [prompt]
        if model.count() == 1:
            return tool_call('saved-call', 'bash', {'command': 'printf saved-output'})
        assert 'saved-output' in tool_history(body)[1]['saved-call']
        return text_answer('first-provider-done')

    def second(body):
        assert real_users(body) == [prompt, question]
        calls, results = tool_history(body)
        assert [call['id'] for call in calls] == ['saved-call']
        assert 'saved-output' in results['saved-call']
        if alternate.count() == 1:
            batch = tool_call('discarded-call', 'bash', {'command': 'touch should-not-run'})
            batch['calls'].append({'id': 'bad-call', 'name': 'bash', 'args': ['private-bad-args']})
            return batch
        messages = json.dumps(body['messages'])
        assert 'invalid tool arguments' in messages and 'private-bad-args' not in messages
        return text_answer('recovered-answer')

    alternate = ModelFixture(second)

    def check():
        case.model.check()
        alternate.check()

    try:
        case.start_model(first)
        config = case.workspace.home / '.thin/config.json'
        settings = json.loads(config.read_bytes())
        providers = settings['llm']['providers']
        providers['alternate'] = dict(providers['owned'], base_url=alternate.start())
        config.write_text(json.dumps(settings) + '\n')
        case.start_daemon()
        view = case.client(project, 'switch-view')
        view.pump_until(lambda: view.idle_after(0, MODEL.encode()), 'initial model', guard=check)
        for line, marker in ((prompt, 'first-provider-done'), ('/model alternate/' + MODEL, 'Model selected'),
                             (question, 'InvalidToolArguments'), ('/retry', 'recovered-answer')):
            mark = view.mark()
            view.send_line(line)
            view.pump_until(lambda: view.idle_after(mark, marker.encode()), marker, guard=check)
            if line == question:
                screen = view.screen_text()
                assert 'HTTP 200' in screen and 'tool call 2' in screen and 'expected a JSON object' in screen
                assert '/retry' in screen and 'Request was not sent' not in screen
                assert 'private-bad-args' not in screen and alternate.count() == 1
        view.send(b'\x04')
        assert view.wait_exit('switch view exit') == 0
        stop_daemon(case)
        check()
        assert case.model.count() == 2 and alternate.count() == 2
        assert not (project / 'should-not-run').exists()
        assert not checkpoint_contains(project, 'private-bad-args')
        return {'providers': 2, 'rejected_calls': 2, 'manual_retries': 1}
    finally:
        try:
            case.close()
        finally:
            alternate.stop()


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
        assert view.screen.bells == 0, 'failed request rang the completion bell'

        model.start()
        mark = view.mark()
        view.send_line('/retry')
        view.pump_until(lambda: view.idle_after(mark) and answer in view.screen_text() and
                        checkpoint_contains(project, answer), 'retry reply committed', guard=model.check)
        mark = view.mark()
        view.send_line('/retry')
        view.pump_until(lambda: view.frame_after(mark) and 'No failed request to retry.' in view.screen_text(),
                        'completed request cannot be retried', guard=model.check)
        view.send(b'\x04')
        assert view.wait_exit('retry view exit') == 0
        assert view.screen.bells == 1, 'successful retry must ring exactly once'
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


def case_review_summary(app, base, daemon):
    case = Case(app, base, 'review-summary-' + ('daemon' if daemon else 'foreground'))
    project = case.workspace.root / 'project'
    project.mkdir(mode=0o700)
    (project / 'a.txt').write_text('first\n')
    first, second = 'initial-answer', 'review-answer'
    counts = '4 calls (1 read, 1 edit, 1 cmd) · '

    def plan(fx, state, body):
        if fx.count() == 1:
            calls = tool_call('before-review', 'bash', {'command': 'printf initial'})
            calls['calls'].extend([
                {'id': 'read-a', 'name': 'read_file', 'args': {'path': 'a.txt'}},
                # Rejected before execution, unlike the missing path below.
                {'id': 'bad-path', 'name': 'read_file', 'args': {'path': 123}},
                {'id': 'read-missing', 'name': 'read_file', 'args': {'path': 'missing.txt'}},
                {'id': 'write-b', 'name': 'write_file', 'args': {'path': 'b.txt', 'content': 'second\n'}},
            ])
            return calls
        if fx.count() == 2:
            return text_answer(first)
        assert fx.count() == 3
        fx.suggestions.complete(dict(body, messages=[dict(role='user', content='/review')]))
        return text_answer(second)

    def rows():
        return [line.strip() for line in view.screen.visible_rows()
                if line.strip() in (first, second) or re.match(r'^\s*\d+ (?:files? via file tools|(?:tool )?calls?)\b', line)]

    def saved_stats(line):
        match = re.fullmatch(r'(.+) · \d{4}-\d\d-\d\d \d\d:\d\d · (\d+ms|\d+\.\d{1,2}s|\d+m\d{2}s)', line)
        assert match, line
        return f'{match[1]} · {match[2]}'

    def close():
        view.send(b'\x04')
        assert view.wait_exit('exit after review') == 0

    try:
        case.start_model(plan)
        if daemon:
            case.start_daemon()
        view = case.client(project, 'initial')
        view.pump_until(lambda: view.idle_after(0), 'ready')
        view.send_line('run a check')
        view.pump_until(lambda: view.idle_after(0) and counts in view.screen_text(), 'initial summary')
        initial = rows()
        assert len(initial) == 2 and initial[0] == first and initial[1].startswith(counts), initial
        assert ' · 1 file (~0 +1 -0)' in initial[1], initial
        initial[1] = saved_stats(initial[1])
        close()

        view = case.spawn(['-c'], project, 'check-counts')
        view.pump_until(lambda: view.idle_after(0) and first in view.screen_text(), 'restored file counts')
        assert rows() == initial, rows()
        view.send_line('/review')
        view.pump_until(lambda: view.idle_after(0) and '0 tool calls' in view.screen_text(), 'review summary')
        live = rows()
        assert len(live) == 4 and live[:3] == [*initial, second], live
        assert live[-1].startswith('0 tool calls'), live
        review_stats = saved_stats(live[-1])
        close()

        view = case.spawn(['-c'], project, 'reopen')
        view.pump_until(lambda: view.idle_after(0) and review_stats in view.screen_text(), 'restored review summary')
        assert rows() == [first, second, review_stats], rows()
        close()
        assert case.model.count() == 3
        return {'answers': 2, 'restored_summaries': 1}
    finally:
        case.close()


def case_retry_after_resume(app, base):
    case = Case(app, base, 'retry-resume')
    project = case.workspace.root / 'project'
    project.mkdir(mode=0o700)
    marker = project / 'once'
    prompt, answer = 'recover-after-tool', 'recovered-final-answer'
    hint = 'Progress saved. Use /retry to continue.'

    class DroppedReply(ModelFixture):
        def emit(self, handler, value):
            if value['kind'] == 'disconnect':
                handler.close_connection = True
                return
            if value['kind'] == 'partial':
                handler.send_response(200)
                handler.send_header('Content-Type', 'text/event-stream')
                handler.end_headers()
                handler.wfile.write(b'data: {"choices":[{"index":0,"delta":{"content":"partial-reply"},"finish_reason":null}]}\n\n')
                handler.close_connection = True
                return
            super().emit(handler, value)

    def plan(body):
        assert real_users(body) == [prompt]
        assert 'partial-reply' not in json.dumps(body), 'incomplete output entered history'
        calls, results = tool_history(body)
        if model.count() == 1:
            assert not calls
            return tool_call('run-once', 'bash', {'command': 'printf x >> once && printf tool-output'})
        assert [call['id'] for call in calls] == ['run-once']
        assert 'tool-output' in results['run-once'] and marker.read_text() == 'x'
        return {2: {'kind': 'disconnect'}, 3: {'kind': 'partial'}, 4: text_answer(answer)}[model.count()]

    model = case.model = DroppedReply(plan)
    try:
        write_config(case.workspace.home, model.start())
        case.start_daemon()
        view = case.client(project, 'drop-view')
        view.pump_until(lambda: view.idle_after(0, MODEL.encode()), 'initial model', guard=model.check)
        mark = view.mark()
        view.send_line(prompt)
        view.pump_until(lambda: view.idle_after(mark) and hint in view.screen_text(),
                        'retry after admitted request', guard=model.check)
        assert '✗ Connection lost.' in view.screen_text() and model.count() == 2
        view.send(b'\x04')
        assert view.wait_exit('close first view') == 0
        stop_daemon(case)
        assert checkpoint_contains(project, 'connection_lost')
        case.start_daemon('restarted-daemon')
        view, mark = case.resume(project, project, session_id(project), prompt, 'retry-resumed')
        view.pump_until(lambda: view.idle_after(mark) and hint in view.screen_text(),
                        'retry hint in restored session', guard=model.check)
        assert '✗ Connection lost.' in view.screen_text() and model.count() == 2
        mark = view.mark()
        view.send_line('/retry')
        view.pump_until(lambda: view.idle_after(mark) and 'partial-reply' in view.screen_text()
                        and view.screen_text().count(hint) == 2, 'retry after interrupted stream', guard=model.check)
        assert 'Request was not sent' not in view.screen_text() and model.count() == 3
        mark = view.mark()
        view.send_line('/retry')
        view.pump_until(lambda: view.idle_after(mark) and answer in view.screen_text()
                        and checkpoint_contains(project, answer), 'continued reply', guard=model.check)
        rows = [line.rstrip() for line in view.screen.visible_rows()]
        end = rows.index(answer)
        assert rows[end - 2:end] == ['/retry', ''], 'expected one blank row after the restored retry'
        view.send(b'\x04')
        assert view.wait_exit('close restored view') == 0
        stop_daemon(case)
        assert model.count() == 4 and marker.read_text() == 'x'
        assert not checkpoint_contains(project, 'partial-reply')
        return {'primary_requests': 4, 'tool_executions': 1}
    finally:
        case.close()


def case_resume_across_modes(app, base):
    case = Case(app, base, 'resume-modes')
    project = case.workspace.root / 'project'
    project.mkdir(mode=0o700)
    turns = []

    def plan(fx, state, body):
        turns.append(real_users(body))
        return text_answer('first-answer' if len(turns) == 1 else 'next-answer')

    def leave(client):
        client.send(b'\x04')
        assert client.wait_exit('close session') == 0

    try:
        case.start_model(plan)
        current = case.client(project, 'original')
        try:
            current.pump_until(lambda: current.idle_after(0), 'foreground ready')
            current.send_line('original-question')
            current.pump_until(lambda: current.idle_after(0, b'first-answer'), 'first answer')
            ident = wait_checkpoint(project, 'first-answer').stem
            index, = (case.workspace.home / '.thin/session-index').glob('*/' + ident + '.json')
            previous = index.read_bytes()
            case.start_daemon()
            case.assert_continue_rejected(project, '-c', 'Session is already in use.')
            other, mark = case.resume(project, project, ident, 'original-question', 'blocked')
            other.pump_until(lambda: other.idle_after(mark, b'Another writer has the selected session locked.'),
                             'foreground owner protected')
            leave(other)
            assert index.read_bytes() == previous and not children_of(case.daemon.proc.pid)
            assert turns == [['original-question']]
            leave(current)
        finally:
            current.cleanup()

        # First import a foreground locator without a title. Then repeat
        # without the per-user index, as for a copied project.
        title = project / '.thin/sessions' / (ident + '.title')
        for label, indexed, picker in (('indexed-picker', True, True),
                                       ('import-picker', False, True),
                                       ('import-continue', False, False)):
            if not indexed:
                index.unlink()
            title.unlink()
            if picker:
                client = case.client(project, label)
                client.pump_until(lambda: client.idle_after(0), 'picker ready')
                row = case.pick_session(client, project, ident, 'original-question')
                assert row().startswith('> original-question ')
                assert not title.exists(), 'browsing must not write an archive title'
                mark = client.mark()
                client.send(b'\r')
            else:
                client = case.spawn(['-c'], project, label)
                mark = 0
            client.pump_until(lambda: client.idle_after(mark, b'first-answer'), 'imported checkpoint')
            rows = [line.strip() for line in client.screen_text().splitlines()]
            assert rows.count('original-question') == rows.count('first-answer') == 1
            assert 'No saved messages' not in client.screen_text()
            client.screen.assert_mode('daemon')
            assert_live_project(case.workspace.home, project, ident, 'daemon')
            assert title.read_text() == 'original-question'
            case.assert_sessions([(ident, project, 'idle', 'original-question')])
            case.pick_session(client, project, ident, 'original-question')
            client.send(b'\x1b')
            client.pump_until(lambda: 'Enter Resume' not in client.screen_text() and client.screen.idle(),
                              'close picker after restore')
            assert len(turns) == 1
            leave(client)
            assert len(children_of(case.daemon.proc.pid)) == 1
            stop_daemon(case)
            if picker:
                case.start_daemon('after-' + label)

        local, mark = case.resume(project, project, ident, 'original-question', 'back-local')
        local.pump_until(lambda: local.idle_after(mark, b'first-answer'), 'local restore')
        local.screen.assert_mode('foreground')
        assert_live_project(case.workspace.home, project, ident, 'foreground')
        local.send_line('next-question')
        local.pump_until(lambda: local.idle_after(mark, b'next-answer'), 'continued locally')
        assert turns == [['original-question'], ['original-question', 'next-question']]
        leave(local)
        assert [path.stem for path in session_files(project)] == [ident]

        # Keep the foreground locator. Legal JSON whitespace pushes all
        # messages beyond the picker preview, forcing a short-ID selection.
        saved, = session_files(project)
        frame = saved.read_bytes()
        assert frame[:9] == b'THINRSM\x00\x03'
        selection_size, payload_size = struct.unpack_from('<IQ', frame, 9)
        start = 21 + selection_size
        padding = b' ' * (256 * 1024)
        saved.write_bytes(frame[:13] + struct.pack('<Q', payload_size + len(padding)) +
                          frame[21:start] + padding + frame[start:])
        title.unlink()
        case.start_daemon('short-id')
        client, mark = case.resume(project, project, ident, ident[:8], 'short-id-picker')
        client.pump_until(lambda: client.idle_after(mark, b'next-answer'), 'short ID history')
        rows = [line.strip() for line in client.screen_text().splitlines()]
        assert 'Resumed session ' + ident[:8] in rows
        for message in ('original-question', 'first-answer', 'next-question', 'next-answer'):
            assert rows.count(message) == 1
        assert title.read_text() == 'original-question' and len(turns) == 2
        leave(client)
        stop_daemon(case)
        return {'turns': len(turns), 'checkpoints': 1}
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
        assert client.screen.bells == 1, 'foreground success must ring exactly once'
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
        assert warm.screen.bells == 0, 'continuing a completed task rang the bell'
        attached, mark = case.resume(other_cwd, project, ident, DETACH_PROMPT, 'completed-resume')
        attached.pump_until(
            lambda: attached.idle_after(mark, DETACH_ANSWER.encode()),
            'attached completed answer', 40, guard=case.model.check)
        assert case.model.count() == 1, 'attach caused new inference'
        assert DETACH_ANSWER in attached.screen_text(), 'completed answer missing after attach'
        attached.send(b'\x04')
        assert attached.wait_exit('attached exit', 25) == 0
        assert attached.screen.bells == 0, 'history replay rang the bell'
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
            title = client.screen.window_title
            if client.screen.busy():
                return any(title == f'{ch} {project.name}' for ch in SPINNERS)
            return title == project.name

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
            wait(lambda: client.idle_after(mark, answer.encode()) and titled(project),
                 'answer and idle project title on selected owner: ' + turn)
            assert client.screen.bells == len(wire_ids), 'expected one bell per completed turn'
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
        wait(lambda: client.frame_after(mark) and client.screen.busy() and titled(a), 'busy A')
        first_title = client.screen.window_title
        wait(lambda: client.frame_after(mark) and client.screen.busy() and titled(a)
             and client.screen.window_title != first_title, 'title spinner advances before the reply')
        assert client.screen.bells == 0, 'title updates rang the bell before completion'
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
        rows = [line.strip() for line in second.screen_text().splitlines()]
        welcome = next(i for i, line in enumerate(rows) if 'Welcome back' in line)
        refusal = next(i for i, line in enumerate(rows) if 'Session open in another terminal' in line)
        assert welcome < rows.index('/resume') < refusal, rows
        assert case.model.count() == 1, 'listing, Esc or refused resume issued inference'

        # The refused launcher still controls its own project, not the occupied
        # session. A second writer or a hidden fork of its history fails here.
        second.send_line('second-console-probe')
        second.pump_until(lambda: second.idle_after(mark, b'second-console-ok'),
                          'refused launcher still usable', guard=case.model.check)
        rows = [line.strip() for line in second.screen_text().splitlines()]
        assert not any('Welcome back' in line for line in rows), rows
        assert rows.count('/resume') == 1 and sum('Session open in another terminal' in line for line in rows) == 1, rows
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
                              (b'\x1b[A', b'\x1b[30;48;5;180m Allow once ')):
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


def stream_row_marker(row):
    # A marker split by the terminal's physical line break cannot match.
    return max((int(value) for value in re.findall(r'K(\d{4})', row)), default=-1)


def case_streaming(app, base, daemon=False, probe=None, *, check_preview=False):
    """A fast SSE must stay incremental while its terminal event is withheld."""
    case = Case(app, base, 'stream-daemon' if daemon else 'stream-foreground')
    release = threading.Event()
    case.state['stream_release'] = release
    case.state['stream_probe'] = probe is not None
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
        if probe is not None:
            probe.start(case, client, sent)
        client.send_line('Stream the owned sequence without tool calls.')
        deadline = time.monotonic() + 15
        latest = -1
        maximum_lag = 0
        updates = 0
        visible_latency_ms = []
        # Keep the same maximum over the whole visible screen. Cache only
        # these synthetic rows and only for the lifetime of this request.
        marker = lru_cache(maxsize=512)(stream_row_marker)
        previous_bytes = -1
        while time.monotonic() < deadline:
            client.pump(0.002)
            case.model.check()
            current = latest
            if len(client.capture) != previous_bytes:
                previous_bytes = len(client.capture)
                current = max(map(marker, client.screen.visible_rows()), default=-1)
            if current > latest:
                observed = time.monotonic()
                # Every newly covered sequence position gets the observation
                # time, not just the freshest chunk (which hides repaint waits).
                visible_latency_ms.extend((observed - sent[index]) * 1000
                                          for index in range(latest + 1, current + 1))
                if probe is not None:
                    probe.observe(current - latest, observed)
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
        if check_preview:
            assert 'K0000' not in client.screen_text(), 'preview leaked into native scrollback'
        elif 'K0000' in client.screen_text():
            # Timing comparisons also run older builds that write rows live.
            check_stream_sequence(client.screen_text(), count)
        latency = stream_measurement(visible_latency_ms, count, daemon)
        print('STREAM_LATENCY ' + json.dumps(latency), flush=True)
        assert not release.is_set(), 'completion gate opened before incremental visibility'
        # The preview already showed K1599. A long answer can need several
        # frames after the composer goes idle, so wait for both ends of the
        # committed transcript before checking every marker exactly once.
        commit_mark = client.mark()
        release.set()
        client.pump_until(lambda: client.idle_after(commit_mark) and 'K0000' in client.screen_text()
                          and 'K1599' in client.screen_text(),
                          'stream final page and idle', 20,
                          guard=case.model.check)
        check_stream_sequence(client.screen_text(), count)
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
            ('automatic resume across modes', case_resume_across_modes),
            ('initial account snapshot without a worker', case_launcher_balance),
            ('model syntax versus unavailable selection', case_model_input_errors),
            ('invalid tool arguments after a provider switch', case_invalid_arguments_after_switch),
            ('refused prompt recovers through /retry', case_retry_refused_prompt),
            ('disconnect continues after /resume', case_retry_after_resume),
            ('foreground review summary after -c', lambda app, root: case_review_summary(app, root, False)),
            ('daemon review summary after -c', lambda app, root: case_review_summary(app, root, True)),
            ('wrong endpoint fails closed', case_wrong_endpoint),
            ('noninteractive listing interrupted before hello reply', case_sessions_signals),
            ('daemon auto-connect and resume completion', case_detach_continues),
            ('fixed-entry /cd project routing', case_project_cd),
            ('busy picker Esc and controller refusal', case_controller),
            ('offline dangerous approval', case_offline_approval),
            ('daemon SIGTERM reclaim', case_daemon_reclaim),
            ('foreground incremental stream', lambda app, root: case_streaming(app, root, check_preview=True)),
            ('daemon incremental stream', lambda app, root: case_streaming(app, root, daemon=True, check_preview=True)),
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
