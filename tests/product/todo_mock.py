#!/usr/bin/env python3
"""Real PTYs and an owned model. Exercise session plans through the product."""
from pathlib import Path
import signal
import sys
import tempfile
import threading

import daemon_mock as h


def run(app, base, daemon):
    case = h.Case(app, base, 'todo-daemon' if daemon else 'todo-local')
    project = case.workspace.root / 'project'
    project.mkdir(mode=0o700, exist_ok=True)
    gate = threading.Event()
    prompt = 'Check six fixture steps.'
    items = [dict(content='fixture step %d' % n, status=status) for n, status in enumerate(
        ('completed', 'in_progress', 'blocked', 'pending', 'pending', 'pending'), 1)]

    def plan(model, state, body):
        names = [x['function']['name'] for x in body['tools']]
        assert names.count('todo_write') == 1
        assert 'todo_write' in body['messages'][0]['content']
        calls, results = h.tool_history(body)
        if h.real_users(body)[-1] == 'Verify clear.':
            assert sum('The session Todo list was cleared.' in h.message_text(m) for m in body['messages']) == 1
            return h.text_answer('Empty plan confirmed.')
        if not calls:
            batch = h.tool_call('plan', 'todo_write', {'todos': items})
            batch['calls'] += h.tool_call('check', 'bash', {'command': 'printf hello'})['calls']
            return batch
        if 'bad-plan' not in results:
            assert 'Todo list updated' in results['plan']
            assert 'hello' in results['check']
            return h.tool_call('bad-plan', 'todo_write', {'todos': [items[1], items[1]]})
        assert 'MultipleActiveTodos' in results['bad-plan']
        if len(h.real_users(body)) == 1:
            assert gate.wait(45)
            return h.text_answer('Fixture paused.')
        if 'complete' not in results:
            return h.tool_call('complete', 'todo_write', {'todos': [dict(i, status='completed') for i in items]})
        return h.text_answer('Fixture complete.')

    def lines():
        return [''.join(row).rstrip() for row in client.screen.grid]

    def visible(s):
        return any(s in row for row in lines())

    def wait(predicate, label):
        try:
            client.pump_until(predicate, label, 12, guard=case.model.check)
        except Exception:
            print(lines(), file=sys.stderr)
            raise

    def quit_client():
        client.send(b'\x04')
        assert client.wait_exit('Todo client exit', 15) == 0

    def details():
        client.send_line('/todo')
        wait(lambda: visible('Todo ·') and visible('fixture step 6'), 'complete list')
        client.send(b'\x1b')
        wait(lambda: not visible('Todo ·'), 'close list')

    try:
        case.start_model(plan)
        if daemon:
            case.start_daemon()
        client = case.client(project, 'plan')
        wait(lambda: client.idle_after(0), 'ready')
        client.send_line(prompt)
        wait(lambda: case.model.count() == 3 and visible('Todo  1/6') and visible('● fixture step 2'), 'current step')
        assert visible('✓ fixture step 1') and visible('! fixture step 3') and visible('○ fixture step 5')
        assert not visible('fixture step 6') and 'todo_write' not in client.text()
        assert any('printf hello' in row and 'bash' in row and '#01' not in row for row in lines()), lines()
        client.send(b'draft\x14')
        wait(lambda: visible('Todo  1/6  ● fixture step 2') and visible('draft') and not visible('fixture step 1'), 'fold')
        client.send(b'\x14\x15')
        wait(lambda: visible('fixture step 1') and not visible('draft'), 'expand')
        details()
        client.send_line('/todo clear')
        wait(lambda: visible('Wait for the task to finish') and visible('Todo  1/6'), 'reject busy clear')
        client.send(b'\x15')
        wait(lambda: client.screen.busy(), 'clear draft only')
        if daemon:
            ident = h.session_id(project)
            client.proc.send_signal(signal.SIGHUP)
            assert client.wait_exit('detach', 10) == 128 + signal.SIGHUP
            other = case.workspace.root / 'other'
            other.mkdir(mode=0o700)
            client, _ = case.resume(other, project, ident, prompt, 'reattach')
            wait(lambda: visible('Todo  1/6') and visible('● fixture step 2'), 'live reattach')
        gate.set()
        wait(lambda: client.screen.idle() and visible('Fixture paused.'), 'paused')
        if not daemon:
            quit_client()
            client = case.spawn(['-c'], project, 'cold')
            wait(lambda: client.screen.idle() and visible('Todo  1/6'), 'cold restore')
        assert case.model.count() == 3
        client.send_line('Finish the fixture.')
        wait(lambda: visible('✓ Todo  6/6') and visible('Fixture complete.'), 'completed')
        wait(lambda: client.screen.idle() and not visible('Todo  6/6'), 'hidden')
        details()
        wait(lambda: client.screen.idle(), 'ready after details')
        client.send_line('/todo clear')
        wait(lambda: visible('Todo list cleared') and client.screen.idle(), 'clear')
        client.send_line('/todo')
        wait(lambda: visible('No Todos'), 'empty plan')
        client.send(b'\x1b')
        wait(lambda: client.screen.idle(), 'ready after clear')
        if not daemon:
            quit_client()
            client = case.spawn(['-c'], project, 'after-clear')
            wait(lambda: client.idle_after(0), 'restore cleared session')
            client.send_line('/todo')
            wait(lambda: visible('No Todos'), 'cleared list stayed empty')
            client.send(b'\x1b')
            wait(lambda: client.screen.idle(), 'close empty list')
        assert case.model.count() == 5
        client.send_line('Verify clear.')
        wait(lambda: client.screen.idle() and visible('Empty plan confirmed.'), 'clear supersedes saved plan')
        assert case.model.count() == 6
        quit_client()
    finally:
        gate.set()
        case.close()


if __name__ == '__main__':
    with tempfile.TemporaryDirectory(prefix='thin-todo-') as root:
        for remote in (False, True):
            run(str(Path(sys.argv[1]).resolve()), Path(root), remote)
    print('PASS Todo panel, mixed calls, validation, shortcuts, persistence, daemon reattach and clear')
