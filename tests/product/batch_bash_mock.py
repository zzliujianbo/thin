#!/usr/bin/env python3
"""Six real foreground commands crossing daemon→PTY; release only on observed state."""
import json
import os
from pathlib import Path
import re
import sys
import tempfile

import daemon_mock as h

TAGS = ('amber', 'birch', 'cedar', 'elm', 'fir', 'lime')
FAILED = 'cedar'  # finish #3 first, while earlier siblings are still blocked
FIRST = ('old', 'near', 'next')
PROMPT = 'Check the owned commands.'
FINAL = 'Batch checked.'
TIMER = re.compile(r'\b\d+(?:\.\d+)?(?:ms|s|m\d+s)\b')
HELPER = '''#!/bin/sh
set -eu
mkdir "started-$1"
if [ "$1" = lime ]; then test -f released-first; fi
IFS= read -r permit < "gate-$1"
test "$permit" = "$1"
printf 'ran-%s' "$1"
if [ "$1" = cedar ]; then exit 23; fi
'''


def command(tag):
    return './hold ' + tag


def plain(tag):
    return {'id': tag, 'name': 'bash', 'args': {'command': 'printf ' + tag}}


BATCH = {'id': 'many', 'name': 'bash', 'args': {'commands': [{'command': command(t)} for t in TAGS]}}
CALLS = [*(plain(t) for t in FIRST), BATCH, plain('after')]


def plan(fx, state, body):
    # One result per actual API tool call, not six synthetic bash calls. Verify
    # ordering, exact arguments, output and exit code in the subsequent POST.
    rounds = [CALLS[:3], [BATCH], CALLS[-1:], []]
    step = state['round']
    assert step < len(rounds) and h.real_users(body) == [PROMPT]
    state['round'] += 1
    expected = sum(rounds[:step], [])
    calls, results = h.tool_history(body)
    assert [(c['id'], c['name'], json.loads(c['arguments'])) for c in calls] == [
        (c['id'], c['name'], c['args']) for c in expected]
    assert [m['tool_call_id'] for m in body['messages'] if m['role'] == 'tool'] == [c['id'] for c in expected]
    for c in expected:
        result = json.loads(results[c['id']])
        if c != BATCH:
            assert result['stdout'] == c['id'] and result['exit_code'] == 0
            continue
        assert result['failed'] and not (result['canceled'] or result['timed_out'] or result['cleanup_failed'])
        assert [(r['index'], r['command'], r['stdout'], r['exit_code'], r['failed']) for r in result['commands']] == [
            (i, command(t), 'ran-' + t, 23 if t == FAILED else 0, t == FAILED) for i, t in enumerate(TAGS, 1)]
    return {'kind': 'tool', 'calls': rounds[step]} if rounds[step] else h.text_answer(FINAL)


def running(row):
    return ('•' in row or '◦' in row) and TIMER.search(row) is not None


def live_batch(c, finished):
    lines = [''.join(row).rstrip() for row in c.screen.grid]
    headers = [row for row in lines if 'batch_bash' in row]
    children = [row for row in lines if './hold ' in row]
    if c.screen.columns == 38:
        # The previous two calls and the batch header still fit above one
        # running command, which changes when only the last slot is left.
        active = 'lime' if finished == 5 else 'amber'
        if not any(command(active) in row and running(row) for row in children):
            return False
    else:
        if len(children) != len(TAGS) or not all(command(tag) in row for tag, row in zip(TAGS, children)):
            return False
        if finished and 'exit 23' not in children[TAGS.index(FAILED)]:
            return False
    return (len(headers) == 1 and running(headers[0]) and f'{finished}/6' in headers[0]
            and headers[0].startswith('#04 ') and 'ran-cedar' not in c.screen.text()
            and sum(row.startswith('#04 ') for row in lines) == 1)


def run(app, base, small, cancel=False):
    case = h.Case(app, base, 'cancel' if cancel else 'small' if small else 'wide')
    project = case.workspace.root / 'project'
    project.mkdir()
    hold = project / 'hold'
    hold.write_text(HELPER)
    hold.chmod(0o700)
    gates = {}
    released = set()

    def release(tag):
        if tag not in released:
            permit = (tag + '\n').encode()
            assert os.write(gates[tag], permit) == len(permit)
            released.add(tag)

    def started(tag):
        return (project / ('started-' + tag)).is_dir()

    try:
        # Linux permits O_RDWR on an owned FIFO. Holding both ends means
        # failure cleanup never blocks waiting for a command that didn't start.
        for tag in TAGS:
            path = project / ('gate-' + tag)
            os.mkfifo(path, 0o600)
            gates[tag] = os.open(path, os.O_RDWR | os.O_NONBLOCK)
        case.state['round'] = 0
        case.start_model(plan, {'command_timeout_ms': 90000})
        case.start_daemon()
        c = h.Child(app, [], project, case.workspace.env(), 'batch',
                    columns=38 if small else 110, rows=8 if small else 30)
        case.children.append(c)
        c.pump_until(lambda: c.idle_after(0), 'initial idle composer', guard=case.model.check)
        c.screen.assert_mode('daemon')
        mark = c.mark()
        c.send_line(PROMPT)

        def frame_when(predicate, label):
            c.pump_until(lambda: c.frame_after(mark) and predicate(), label, 20, guard=case.model.check)

        def first_wave():
            if not all(started(t) for t in TAGS[:5]):
                return False
            assert not started(TAGS[-1]), 'sixth command entered the occupied five slots'
            return c.screen.busy() and live_batch(c, 0)

        frame_when(first_wave, 'one batch with command details below its header')
        if not small:
            assert c.screen.window_title[0] in h.SPINNERS
            assert sum(ch in h.SPINNERS for row in c.screen.grid for ch in row) == 1
            assert 'printf old' not in c.screen.text()
            assert all(f'printf {tag}' in c.screen.text() for tag in FIRST[1:])
        mark = c.mark()
        (project / 'released-first').touch()
        release(FAILED)
        frame_when(lambda: live_batch(c, 1), 'one command settled in the live count')
        if cancel:
            mark = c.mark()
            c.send(b'\x03')
            frame_when(lambda: '> Continue' in c.screen.text(), 'stop confirmation')
            mark = c.mark()
            c.send(b'\x1b[C')
            frame_when(lambda: '> Stop task' in c.screen.text(), 'stop choice acknowledged')
            mark = c.mark()
            c.send(b'\r')
            c.pump_until(lambda: c.idle_after(mark) and '– batch_bash  canceled' in c.screen.text(),
                         'canceled parent retained after idle', 25, guard=case.model.check)
            lines = [''.join(row).rstrip() for row in c.screen.grid]
            assert sum('batch_bash' in row for row in lines) == 1
            assert not any('./hold ' in row for row in lines)
            assert not started('lime') and 'ran-cedar' not in c.screen.text()
            assert case.state['round'] == case.model.count() == 2
            c.send(b'\x04')
            assert c.wait_exit('canceled case exit') == 0
            c.assert_termios_restored()
            return
        mark = c.mark()
        for t in TAGS[:5]:
            release(t)
        frame_when(lambda: started('lime') and live_batch(c, 5), 'last command running after capacity released')
        mark = c.mark()
        release('lime')
        c.pump_until(lambda: c.idle_after(mark) and FINAL in c.screen.text(), 'final answer and idle', 25, guard=case.model.check)
        assert all(label not in c.screen.text() for label in ('batch_bash', 'printf ', './hold '))
        assert case.state['round'] == case.model.count() == 4
        c.send(b'\x04')
        assert c.wait_exit('normal exit') == 0
        c.assert_termios_restored()
    finally:
        for tag in gates:
            release(tag)
            os.close(gates[tag])
        case.close()


def signal_case(app, base):
    """Check the model's next request, including the distinction between SIGTERM and exit 143."""
    case = h.Case(app, base, 'signals')
    project = case.workspace.root / 'project'
    project.mkdir()
    # Thin starts a new group led by this shell. Restrict pkill to that group.
    # Systems without procps-ng can still test signal reporting with a builtin.
    command = """if pkill --version 2>/dev/null | grep -q procps-ng; then
    pkill -g "$$" -f -- thin-owned-self-match
else
    kill -TERM "$$"
fi
printf unreachable > continued"""
    calls = [
        {'id': 'single', 'name': 'bash', 'args': {'command': command}},
        {'id': 'batch', 'name': 'bash', 'args': {'commands': [
            {'command': 'exit 143'}, {'command': 'kill -TERM "$$"'}, {'command': 'true'}]}},
    ]

    def signal_plan(fx, state, body):
        _, results = h.tool_history(body)
        if not results:
            bash, = [t['function'] for t in body['tools'] if t['function']['name'] == 'bash']
            assert all(s in bash['description'] for s in ('/bin/bash -c', 'pkill -f', 'background=true', 'job ID'))
            return {'kind': 'tool', 'calls': calls}
        exited, terminated, success = json.loads(results['batch'])['commands']
        for result in (json.loads(results['single']), terminated):
            assert (result['signal'], result['signal_name']) == (15, 'SIGTERM')
            assert not (result['timed_out'] or result['canceled'] or result['cleanup_failed'])
            assert 'exit_code' not in result and 'hint' not in result
        assert (exited['exit_code'], success['exit_code']) == (143, 0)
        for result in (exited, success):
            assert 'signal' not in result and 'signal_name' not in result
        return h.text_answer(FINAL)

    try:
        case.start_model(signal_plan)
        case.start_daemon()
        c = case.client(project, 'signals')
        c.pump_until(lambda: c.idle_after(0), 'signals idle', guard=case.model.check)
        mark = c.mark()
        c.send_line(PROMPT)
        c.pump_until(lambda: c.idle_after(mark) and FINAL in c.screen.text(), 'signal results', 25, guard=case.model.check)
        assert case.model.count() == 2 and not (project / 'continued').exists()
        c.send(b'\x04')
        assert c.wait_exit('signals exit') == 0
        c.assert_termios_restored()
    finally:
        case.close()


def risk_case(app, base):
    case = h.Case(app, base, 'risk')
    project = case.workspace.root / 'project'
    project.mkdir()
    sentinel = project / '.ssh' / 'test-marker'
    sentinel.parent.mkdir()
    sentinel.write_text('untouched')
    (project / 'sample.json').write_text('{"count":42}')
    data = """curl -fsS "file://$PWD/sample.json" | python3 -c 'import json,sys; print(json.load(sys.stdin)["count"])'"""
    safe = {'id': 'safe', 'name': 'bash', 'args': {'commands': [{'command': data}]}}
    blocked = {'id': 'blocked', 'name': 'bash', 'args': {'commands': [
        {'command': 'touch should-not-start'}, {'command': 'rm -f .ssh/test-marker'}]}}

    def risk_plan(fx, state, body):
        _, results = h.tool_history(body)
        if not results:
            return {'kind': 'tool', 'calls': [safe]}
        item, = json.loads(results['safe'])['commands']
        assert item['exit_code'] == 0 and item['stdout'].strip() == '42'
        if 'blocked' not in results:
            return {'kind': 'tool', 'calls': [blocked]}
        assert json.loads(results['blocked']) == {'operation': 'bash_prepare', 'error': 'HighRiskBatch',
                                                  'blocked_index': 2, 'risk': 'sensitive_write'}
        return h.text_answer(FINAL)

    try:
        case.start_model(risk_plan)
        case.start_daemon()
        c = h.Child(app, [], project, case.workspace.env(), 'risk', columns=108, rows=30)
        case.children.append(c)
        c.pump_until(lambda: c.idle_after(0), 'risk fixture idle', guard=case.model.check)
        mark = c.mark()
        c.send_line(PROMPT)
        c.pump_until(lambda: c.idle_after(mark) and FINAL in c.screen.text(), 'batch prepare result', 25, guard=case.model.check)
        lines = [''.join(row).rstrip() for row in c.screen.grid]
        assert all('batch_bash' not in row and 'should-not-start' not in row for row in lines)
        assert 'unreported' not in c.screen.text()
        assert not (project / 'should-not-start').exists() and sentinel.read_text() == 'untouched'
        assert case.model.count() == 3
        c.send(b'\x04')
        assert c.wait_exit('risk case exit') == 0
        c.assert_termios_restored()
    finally:
        case.close()


if __name__ == '__main__':
    app = str(Path(sys.argv[1]).resolve(strict=True))
    with tempfile.TemporaryDirectory(prefix='thin-batch-bash-') as tmp:
        for small in (False, True):
            run(app, tmp, small)
        run(app, tmp, False, cancel=True)
        signal_case(app, tmp)
        risk_case(app, tmp)
    print('PASS batch bash: data pipeline and blocked batch, daemon PTYs, five running/one queued, independent exit 23, three logical groups, small viewport, canceled group retained')
