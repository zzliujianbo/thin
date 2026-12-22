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
    return ('●' in row or '○' in row) and TIMER.search(row) is not None


def group(lines, ordinal, label):
    return [i for i, row in enumerate(lines) if row.startswith(f'#{ordinal:02d} ') and label in row.split()]


def group_rows(c, settled=False):
    """Return six separate unnumbered command lines within the fourth group.

    Two plain groups must survive in the same current screen; the oldest of
    the previous groups must be gone. Never match a prior screen.
    """
    lines = [''.join(row).rstrip() for row in c.screen.grid]
    visible = (3, 4, 5) if settled else (2, 3, 4)
    headers = [group(lines, n, 'batch_bash' if n == 4 else 'bash') for n in visible]
    if any(len(hits) != 1 for hits in headers) or any(group(lines, n, 'bash') for n in range(1, visible[0])):
        return None
    positions = {n: hits[0] for n, hits in zip(visible, headers)}
    title = lines[positions[4]]
    if title.split()[1] not in (('!',) if settled else ('●', '○')):
        return None
    if not TIMER.fullmatch(title.split()[-1]) or ('partial failure' in title) != settled:
        return None
    if list(positions.values()) != sorted(positions.values()):
        return None
    if any('printf ' + CALLS[n - 1]['id'] not in lines[i] for n, i in positions.items() if n != 4):
        return None
    indexes = [[i for i, row in enumerate(lines) if command(t) in row] for t in TAGS]
    if any(len(hits) != 1 for hits in indexes):
        return None
    ix = [hits[0] for hits in indexes]
    if any(not lines[row].lstrip().startswith(f'↳ {index}. ') for index, row in enumerate(ix, 1)):
        return None
    if (ix != sorted(set(ix)) or ix[0] <= positions[4] or ix[-1] >= positions.get(5, len(lines)) or
            any(re.match(r'^\s*[#+]\d+\s', lines[i]) for i in ix)):
        return None
    return dict(zip(TAGS, (lines[i] for i in ix)))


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
            if small:
                return c.screen.busy()
            rows = group_rows(c)
            return (rows and all(running(rows[t]) for t in TAGS[:5])
                    and '·' in rows['lime'] and 'queued' in rows['lime'].split() and not TIMER.search(rows['lime']))

        frame_when(first_wave, 'five actual running commands and sixth waiting; three logical groups')
        if not small:
            # The group and its five running commands stay still. Only the
            # composer and the title get a braille indicator.
            assert c.screen.busy() and c.screen.window_title[0] in h.SPINNERS
            assert sum(ch in h.SPINNERS for row in c.screen.grid for ch in row) == 1
            assert sum(row.count('●') + row.count('○') for row in c.screen.grid) == 6
        mark = c.mark()
        (project / 'released-first').touch()
        release(FAILED)
        if not small:
            def one_failed():
                rows = group_rows(c)
                return rows and '✗' in rows[FAILED] and 'exit 23' in rows[FAILED] and all(
                    running(rows[t]) for t in TAGS[:5] if t != FAILED)
            frame_when(one_failed, 'third command exited 23 in place while earlier siblings still running')
        if cancel:
            mark = c.mark()
            c.send(b'\x03')
            frame_when(lambda: '> Continue' in c.screen.text(), 'stop confirmation')
            mark = c.mark()
            c.send(b'\x1b[C')
            frame_when(lambda: '> Stop task' in c.screen.text(), 'stop choice acknowledged')
            mark = c.mark()
            c.send(b'\r')
            c.pump_until(lambda: c.idle_after(mark) and '#04 – batch_bash  canceled' in c.screen.text(),
                         'canceled parent retained after idle', 25, guard=case.model.check)
            lines = [''.join(row).rstrip() for row in c.screen.grid]
            assert len(group(lines, 4, 'batch_bash')) == 1
            for tag in TAGS:
                rows = [line for line in lines if command(tag) in line]
                assert len(rows) == 1
                if tag == FAILED:
                    assert 'exit 23' in rows[0]
                elif tag == 'lime':
                    assert 'skipped' in rows[0] and not TIMER.search(rows[0])
                else:
                    assert '–' in rows[0] and 'canceled' in rows[0] and TIMER.search(rows[0])
            assert not started('lime') and 'ran-cedar' not in c.screen.text()
            assert case.state['round'] == case.model.count() == 2
            c.send(b'\x04')
            assert c.wait_exit('canceled case exit') == 0
            c.assert_termios_restored()
            return
        mark = c.mark()
        for t in TAGS[:5]:
            release(t)
        if not small:
            def last_running():
                rows = group_rows(c)
                return started('lime') and rows and running(rows['lime']) and all(
                    '✓' in rows[t] for t in TAGS[:5] if t != FAILED) and '✗' in rows[FAILED]
            frame_when(last_running, 'sixth command running after capacity released; independent terminal rows')
        else:
            frame_when(lambda: started('lime') and c.screen.busy(), 'busy short viewport admits last command')
        mark = c.mark()
        release('lime')
        c.pump_until(lambda: c.idle_after(mark) and FINAL in c.screen.text(), 'final answer and idle', 25, guard=case.model.check)
        if not small:
            rows = group_rows(c, settled=True)
            assert rows, 'final three groups lost, duplicated or renumbered'
            assert 'exit 23' in rows[FAILED] and all(('✗' if t == FAILED else '✓') in rows[t] for t in TAGS)
            assert all('exit 0' not in row for row in rows.values())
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
        assert any('command 2 blocked for safety: sensitive path modification' in row for row in lines)
        for cmd in blocked['args']['commands']:
            assert any(cmd['command'] in row and 'not started' in row for row in lines)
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
