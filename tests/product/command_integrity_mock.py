#!/usr/bin/env python3
"""Compare an owned model's decoded scripts with Bash's actual -c argument."""
import json
from pathlib import Path
import sys
import tempfile
import threading

import daemon_fixture as h


def run(app, base):
    case = h.Case(app, base, 'integrity')
    project = case.workspace.root / 'project'
    project.mkdir(mode=0o700)
    (project / 'sub dir').mkdir()
    (project / '.ssh').mkdir(mode=0o700)
    release = threading.Event()
    long_script = (
        "  cd 'sub dir' && printf '%s' \"$BASH_EXECUTION_STRING\" > received\n"
        "\tprintf '%s\\n' '中文  $x \"quoted\" *' | cat > output 2>/dev/null\n"
        "# " + "padding " * 140 + "\n"
        "printf '%s' TAIL_PROBE >> output  \n")
    approved = "printf '%s' \"$BASH_EXECUTION_STRING\" > .ssh/proof"
    failed = "printf x >> attempts\nprintf 'fixture-diagnostic' >&2\nexit 2"
    # Only the second batch sleeps. Duration is display metadata, while changing
    # the effective timeout starts a new run of equivalent model calls.
    batch = ["  if [ -e first ] && [ ! -e delay ]; then sleep 0.2; : > delay; fi\n"
             "printf '%s' \"$BASH_EXECUTION_STRING\" > first\n"
             "printf y >> batch_attempts\n",
             "printf '%s' \"$BASH_EXECUTION_STRING\" > second\nexit 3"]
    background = "  printf '%s' \"$BASH_EXECUTION_STRING\" > service\n"
    sequence = [
        ('long', dict(command=long_script)),
        ('allow', dict(command=approved)),
        ('failure', dict(command=failed)),
        ('batch1', dict(commands=[dict(command=c) for c in batch])),
        ('batch2', dict(timeout_ms=5000, commands=[dict(command=c) for c in batch])),
        ('batch3', dict(commands=[dict(timeout_ms=5000, command=c) for c in batch])),
        ('batch4', dict(commands=[dict(command=c) for c in batch], timeout_ms=5000)),
        ('timeout', dict(command='sleep 5', timeout_ms=100)),
        ('invalid', dict(command='printf bad > invalid', timeout_ms=0)),
        ('service', dict(command=background, background=True)),
        ('deny', dict(command="printf bad > .ssh/denied")),
    ]

    def plan(model, state, body):
        assert h.real_users(body) == ['Check the scripts.']
        calls, results = h.tool_history(body)
        n = len(calls)
        assert n == len(results) == model.count() - 1
        notes = '\n'.join(h.message_text(m) for m in body['messages']
                          if h.message_text(m).startswith(h.CONTEXT_PREFIX))
        assert 'fixture-diagnostic' not in notes
        assert 'session cwd' in body['messages'][0]['content']
        if n:
            name, args = sequence[n - 1]
            assert calls[-1]['id'] == name and json.loads(calls[-1]['arguments']) == args
            if name == 'long':
                assert (project / 'sub dir/received').read_bytes() == long_script.encode()
                assert (project / 'sub dir/output').read_text() == '中文  $x "quoted" *\nTAIL_PROBE'
                assert release.wait(15), 'preview check timed out'
            elif name == 'allow':
                assert (project / '.ssh/proof').read_bytes() == approved.encode()
            elif name == 'failure':
                assert '"exit_code":2' in results[name] and 'fixture-diagnostic' in results[name]
                assert notes.count('A shell call failed.') == 1
            elif name.startswith('batch'):
                for path, script in zip(('first', 'second'), batch):
                    assert (project / path).read_bytes() == script.encode()
                assert notes.count('A shell batch had failures.') == 1
                assert notes.count('Three consecutive') == int(name == 'batch4')
            elif name == 'timeout':
                assert '"timed_out":true' in results[name] and 'A shell command timed out.' in notes
            elif name == 'invalid':
                assert 'InvalidCommandTimeout' in results[name] and not (project / 'invalid').exists()
                assert 'rejected before execution' in notes
            elif name == 'deny':
                assert 'Shell approval was denied.' in notes and not (project / '.ssh/denied').exists()
        if n == len(sequence):
            return h.text_answer('Scripts checked.')
        name, args = sequence[n]
        return h.tool_call(name, 'bash', args)

    try:
        case.start_model(plan)
        client = case.client(project, 'integrity')

        def wait(predicate, label):
            client.pump_until(predicate, label, 15, guard=case.model.check)

        wait(lambda: client.idle_after(0), 'ready')
        client.send_line('Check the scripts.')
        wait(lambda: case.model.count() == 2 and 'sub dir' in client.screen.text(), 'long preview')
        assert 'TAIL_PROBE' not in client.screen.text()
        release.set()
        wait(lambda: 'Allow once' in client.screen.text() and approved in client.screen.text(), 'full approval')
        assert not (project / '.ssh/proof').exists()
        client.send(b'\r')
        wait(lambda: 'Allow once' in client.screen.text() and '.ssh/denied' in client.screen.text(), 'denial')
        before = client.mark()
        client.send(b'\x1b[B')
        wait(lambda: client.frame_after(before, b'\x1b[7m Deny '), 'selected deny')
        client.send(b'\r')
        wait(lambda: client.screen.idle() and 'Scripts checked.' in client.screen.text(), 'finished')
        assert case.model.count() == len(sequence) + 1
        assert (project / 'attempts').read_bytes() == b'x'
        assert (project / 'batch_attempts').read_bytes() == b'yyyy'
        assert (project / 'service').read_bytes() == background.encode()
        client.send(b'\x04')
        assert client.wait_exit('exit') == 0
    finally:
        release.set()
        case.close()


if __name__ == '__main__':
    with tempfile.TemporaryDirectory(prefix='thin-command-integrity-') as root:
        run(str(Path(sys.argv[1]).resolve()), root)
    print('PASS exact scripts, approval, denial, preview clipping and shell recovery')
