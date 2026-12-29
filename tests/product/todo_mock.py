#!/usr/bin/env python3
"""Real PTYs and an owned model. Exercise session plans through the product."""
import os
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
        assert 'the first tool call must be todo_write' in body['messages'][0]['content']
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
        snapshots = [h.message_text(m) for m in body['messages'] if 'Saved Todo snapshot' in h.message_text(m)]
        assert len(snapshots) == 1 and 'fixture step 2' in snapshots[0] and 'no authorization' in snapshots[0]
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
        wait(lambda: case.model.count() == 3 and 'Todo 1/6' in lines() and visible('• fixture step 2'), 'current step')
        assert visible('✓ fixture step 1') and visible('! fixture step 3') and visible('◦ fixture step 5')
        assert not visible('/todo') and not visible('1–5')
        assert not visible('fixture step 6') and 'todo_write' not in client.text()
        assert any('printf hello' in row and 'bash' in row and row.startswith('#01 ') for row in lines()), lines()
        client.send(b'draft\x14')
        wait(lambda: 'Todo 1/6' in lines() and visible('draft') and not visible('fixture step '), 'fold')
        client.send(b'\x14\x15')
        wait(lambda: visible('fixture step 1') and not visible('draft'), 'expand')
        details()
        client.send_line('/todo clear')
        wait(lambda: visible('Wait for the task to finish') and 'Todo 1/6' in lines(), 'reject busy clear')
        client.send(b'\x15')
        wait(lambda: client.screen.busy(), 'clear draft only')
        if daemon:
            ident = h.session_id(project)
            client.proc.send_signal(signal.SIGHUP)
            assert client.wait_exit('detach', 10) == 128 + signal.SIGHUP
            other = case.workspace.root / 'other'
            other.mkdir(mode=0o700)
            client, _ = case.resume(other, project, ident, prompt, 'reattach')
            wait(lambda: 'Todo 1/6' in lines() and visible('• fixture step 2'), 'live reattach')
        gate.set()
        wait(lambda: client.screen.idle() and visible('Fixture paused.') and visible('Ⅱ fixture step 2'), 'paused')
        if not daemon:
            quit_client()
            client = case.spawn(['-c'], project, 'cold')
            wait(lambda: client.screen.idle() and 'Todo 1/6' in lines() and visible('Ⅱ fixture step 2'), 'cold restore')
        assert case.model.count() == 3
        details()
        assert visible('Ⅱ fixture step 2')
        client.send_line('Finish the fixture.')
        wait(lambda: 'Todo 6/6' in lines() and visible('Fixture complete.'), 'completed')
        wait(lambda: client.screen.idle() and not visible('Todo 6/6'), 'hidden')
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


def live_steps(app, base, daemon):
    """Hold each command until its *preceding* plan update is on screen."""
    case = h.Case(app, base, 'steps-daemon' if daemon else 'steps-local')
    project = case.workspace.root / 'project'
    project.mkdir(mode=0o700)
    names = ['Inspect fixture', 'Change fixture', 'Check fixture']
    finish = threading.Event()

    def plan(model, state, body):
        _, results = h.tool_history(body)
        for step in range(len(names) + 1):
            if f'plan{step}' in results:
                continue
            if step:
                assert f'released{step - 1}' in results[f'work{step - 1}']
            items = [dict(content=name, status='completed' if i < step else
                          'in_progress' if i == step else 'pending') for i, name in enumerate(names)]
            batch = h.tool_call(f'plan{step}', 'todo_write', {'todos': items})
            if step < len(names):
                cmd = f'touch started{step} && read line < gate && printf released{step}'
                batch['calls'] += h.tool_call(f'work{step}', 'bash', {'command': cmd})['calls']
            return batch
        assert finish.wait(45)
        return h.text_answer('All steps finished.')

    gate = project / 'gate'
    os.mkfifo(gate, 0o600)
    fd = os.open(gate, os.O_RDWR | os.O_NONBLOCK)
    try:
        case.start_model(plan)
        if daemon:
            case.start_daemon()
        client = case.client(project, 'steps')

        def wait(predicate, label):
            client.pump_until(predicate, label, 12, guard=case.model.check)

        wait(lambda: client.idle_after(0), 'ready')
        client.send_line('Inspect, change and check the fixture.')
        for step, name in enumerate(names):
            wait(lambda: (project / f'started{step}').exists() and
                 f'Todo {step}/3' in client.screen.text() and f'• {name}' in client.screen.text(),
                 f'live step {step + 1}')
            for done in names[:step]:
                assert f'✓ {done}' in client.screen.text()
            assert case.model.count() == step + 1
            os.write(fd, b'go\n')
        wait(lambda: 'Todo 3/3' in client.screen.text(), 'completion before final reply')
        finish.set()
        wait(lambda: client.screen.idle() and 'All steps finished.' in client.screen.text(), 'done')
        assert case.model.count() == 5
        client.send(b'\x04')
        assert client.wait_exit('exit') == 0
    finally:
        finish.set()
        os.close(fd)
        case.close()


def reviews(app, base):
    case = h.Case(app, base, 'todo-reviews')
    project = case.workspace.root / 'project'
    project.mkdir(mode=0o700)
    (project / 'sample').write_text('fixture')
    items = [dict(content='Inspect', status='in_progress'), dict(content='Verify', status='pending')]

    def plan(model, state, body):
        msgs = body['messages']
        notes = [h.message_text(m) for m in msgs if 'Todo review.' in h.message_text(m)]
        calls, results = h.tool_history(body)
        assert h.real_users(body) == ['Work on the fixture.']
        assert all(note.startswith('[Context material') for note in notes)
        if not calls:
            return dict(kind='tool', calls=[dict(id='r%d' % i, name='read_file', args={'path': 'sample'})
                                           for i in range(4)])
        if 'inspect' not in results:
            assert not notes
            return h.tool_call('inspect', 'bash', {'command': 'printf inspect'})
        if 'again' not in results:
            assert len(notes) == 1 and 'without a Todo update' in notes[0] and 'Progress review.' in notes[0]
            return h.tool_call('again', 'bash', {'command': 'printf again'})
        if 'plan' not in results:
            assert len(notes) == 1
            return h.tool_call('plan', 'todo_write', {'todos': items})
        for i, step in enumerate(['first', 'second', 'third', 'fourth', 'fifth']):
            if step not in results:
                assert len(notes) == 1 + (i + 1) // 2
                if i:
                    assert '0/2 completed. Step 1 is in_progress.' in notes[-1]
                    assert 'todo_write FIRST' in notes[-1]
                batch = h.tool_call(step, 'bash', {'command': 'printf ' + step})
                if step == 'second':
                    batch['calls'] += h.tool_call('unchanged', 'todo_write', {'todos': items})['calls']
                return batch
        if 'advance' not in results:
            assert 'Todo list unchanged' in results['unchanged']
            assert len(notes) == 4 and '0/2 completed. Step 1 is in_progress.' in notes[-1]
            batch = h.tool_call('advance', 'todo_write', {'todos': [
                dict(items[0], status='completed'), dict(items[1], status='in_progress')]})
            batch['calls'] += h.tool_call('check', 'bash', {'command': 'printf verified'})['calls']
            return batch
        assert len(notes) == 5 and '1/2 completed. Step 2 is in_progress.' in notes[-1]
        if 'complete' not in results:
            assert 'verified' in results['check']
            return h.tool_call('complete', 'todo_write', {'todos': [dict(i, status='completed') for i in items]})
        return h.text_answer('Review finished.')

    try:
        case.start_model(plan)
        client = case.client(project, 'reviews')
        client.pump_until(lambda: client.idle_after(0), 'ready', guard=case.model.check)
        client.send_line('Work on the fixture.')
        client.pump_until(lambda: client.screen.idle() and 'Review finished.' in client.screen.text(),
                          'review complete', 15, guard=case.model.check)
        assert 'Todo review.' not in client.text()
        assert case.model.count() == 12
        client.send(b'\x04')
        assert client.wait_exit('exit') == 0
    finally:
        case.close()


def work_reviews(app, base):
    case = h.Case(app, base, 'work-reviews')
    project = case.workspace.root / 'project'
    project.mkdir(mode=0o700)
    target = project / 'sample'
    target.write_text('old')
    (project / 'test_sample.py').write_text(
        'import unittest, pathlib\n'
        'class Test(unittest.TestCase):\n'
        '    def test_value(self): self.assertEqual(pathlib.Path("sample").read_text(), "new external")\n')

    def plan(model, state, body):
        calls, results = h.tool_history(body)
        assert h.real_users(body) == ['Fix the fixture and verify it.']
        notes = '\n'.join(h.message_text(m) for m in body['messages']
                          if h.message_text(m).startswith('[Context material'))
        if len(calls) < 3:
            assert 'Three consecutive' not in notes
            pages = [{'path': 'sample'}, {'offset': 0, 'path': 'sample'},
                     {'limit': 32768, 'path': 'sample', 'offset': 0}]
            return h.tool_call('read%d' % len(calls), 'read_file', pages[len(calls)])
        assert notes.count('Three consecutive') == 1
        if 'stale' not in results:
            target.write_text('old external')
            return h.tool_call('stale', 'write_file', {'path': 'sample', 'overwrite': True, 'content': 'new'})
        assert 'FileChanged' in results['stale']
        if 'fresh' not in results:
            assert target.read_text() == 'old external' and 'File changes recorded' not in notes
            return h.tool_call('fresh', 'read_file', {'path': 'sample'})
        if 'edit' not in results:
            return h.tool_call('edit', 'edit_file', {'path': 'sample', 'edits': [
                {'old_text': 'old', 'new_text': 'new'}]})
        assert target.read_text() == 'new external'
        assert notes.count('File changes recorded') == 1
        if 'verify' not in results:
            assert 'lasting convention' not in notes
            return h.tool_call('verify', 'bash', {'command': 'python3 -m unittest -q'})
        assert '"exit_code":0' in results['verify'] and notes.count('lasting convention') == 1
        return h.text_answer('Checks finished.')

    try:
        case.start_model(plan)
        client = case.client(project, 'work')
        client.pump_until(lambda: client.idle_after(0), 'ready', guard=case.model.check)
        client.send_line('Fix the fixture and verify it.')
        client.pump_until(lambda: client.screen.idle() and 'Checks finished.' in client.screen.text(),
                          'checks complete', 15, guard=case.model.check)
        assert case.model.count() == 8
        client.send(b'\x04')
        assert client.wait_exit('exit') == 0
    finally:
        case.close()


if __name__ == '__main__':
    with tempfile.TemporaryDirectory(prefix='thin-todo-') as root:
        for remote in (False, True):
            run(str(Path(sys.argv[1]).resolve()), Path(root), remote)
            live_steps(str(Path(sys.argv[1]).resolve()), Path(root), remote)
        reviews(str(Path(sys.argv[1]).resolve()), Path(root))
        work_reviews(str(Path(sys.argv[1]).resolve()), Path(root))
    print('PASS Todo live steps, reviews, mixed calls, validation, shortcuts, persistence, daemon reattach and clear')
