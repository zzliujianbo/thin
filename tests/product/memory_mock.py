"""Project memory, using only a private project, a real PTY and loopback chat."""
import json
from pathlib import Path
import sys
import tempfile
from unittest.mock import patch

import daemon_mock as h


def run_memory(app, root, daemon):
    case = h.Case(app, root, 'memory-' + ('daemon' if daemon else 'foreground'))
    home = case.workspace.home
    directory = home / '.thin' / 'memory'

    def plan(body):
        user = h.real_users(body)[-1:]
        _, results = h.tool_history(body)
        if user == ['Add a build check']:
            # The user previewed this topic and the assistant saw it in recall.
            # Neither is a versioned tool read.
            change = {'action': 'write', 'topic': 'project-compile.md', 'content': 'Run the smoke test.'}
            if 'replace' not in results:
                return h.tool_call('replace', 'memory', change)
            assert results['replace'] == 'ReadMemoryBeforeReplacing'
            if 'read_current' not in results:
                return h.tool_call('read_current', 'memory', {'action': 'read', 'topic': 'project-compile'})
            current = json.loads(results['read_current'])
            assert current['content'] == 'Compile using the revised script.'
            if 'merge_check' not in results:
                return h.tool_call('merge_check', 'memory', dict(change, action='merge', revision=current['revision']))
            return h.text_answer('Check added.')
        if user != ['Save the project convention']:
            return h.text_answer('Synthetic reply.')
        args = {'action': 'write', 'topic': 'project-convention.md', 'content': 'Use the build script.'}
        if 'wrong_revision' not in results:
            return h.tool_call('wrong_revision', 'memory', dict(args, revision='0' * 32))
        assert results['wrong_revision'] == 'MemoryConflictReadAgain'
        if 'new_topic' not in results:
            assert not (directory / args['topic']).exists()
            return h.tool_call('new_topic', 'memory', args)
        return h.text_answer('Convention saved.')

    model = case.model = h.ModelFixture(plan)
    try:
        h.write_config(home, model.start())
        directory.mkdir(mode=0o700)
        topic = directory / 'project-compile.md'
        topic.write_text('Compile with the build script.')
        if daemon:
            case.start_daemon()
        env = case.workspace.env()
        env['THIN_MEMORY_DEBUG'] = '1'
        with patch.object(case.workspace, 'env', return_value=env):
            client = case.client(home, 'memory')
        def visible():
            return '\n'.join(''.join(row).rstrip() for row in client.screen.grid)
        def wait(mark, predicate, label):
            client.pump_until(lambda: client.frame_after(mark) and predicate(), label, 12, guard=model.check)
        def send(data, fragment):
            mark = client.mark()
            client.send(data)
            wait(mark, lambda: fragment in visible(), fragment)
        def close():
            mark = client.mark()
            client.send(b'\x1b')
            wait(mark, client.screen.idle, 'return from memory')
        wait(0, lambda: h.MODEL in visible() and client.screen.idle(), 'ready')
        send(b'/memory', '> /memory')
        send(b'\r', 'Browse topics')
        send(b'\r', 'project-compile.md')
        send(b'\x7f', 'Browse topics')
        send(b'2', '/memory search')
        send(b'compile\r', '1 matches')
        close()
        send(b'/memory recent\r', 'Recent changes')
        close()
        send(b'/memory read project-compile\r', 'Compile with the build script.')
        close()
        send(b'/memory maintenance\r', 'No topics deleted')
        close()
        send(b'/memory rebuild\r', 'Index rebuilt')
        close()
        assert model.count() == 0
        assert topic.read_text() == 'Compile with the build script.'
        assert (directory / '.index').stat().st_mode & 0o777 == 0o600
        send(b'Compile the code\r', '1 recalled')
        send(b'/memory recall\r', 'Last recall')
        assert 'project-compile.md' in visible()
        assert model.count() == 1
        assert "Compile with the build script." in str(model.snapshot()[0]['messages'])
        close()
        topic.write_text('Compile using the revised script.')
        mark = client.mark()
        client.send(b'continue\r')
        wait(mark, lambda: model.count() == 2 and client.screen.idle(), 'second turn')
        assert "Compile using the revised script." in str(model.snapshot()[1]['messages'])
        send(b'/memory recall\r', 'Last recall')
        assert 'project-compile.md' in visible()
        close()
        mark = client.mark()
        client.send(b'Add a build check\r')
        wait(mark, lambda: client.idle_after(mark, b'Check added.'), 'read and merge existing topic')
        output = client.capture[mark:]
        assert b'ReadMemoryBeforeReplacing' in output and b'Topic exists.' in output
        assert b'Run the smoke test.' not in output
        assert topic.read_text() == 'Compile using the revised script.\nRun the smoke test.'
        mark = client.mark()
        client.send(b'Save the project convention\r')
        wait(mark, lambda: client.idle_after(mark, b'Convention saved.'), 'new topic after revision conflict')
        output = client.capture[mark:]
        assert b'MemoryConflictReadAgain' in output and b'tool failed' not in output
        assert b'Use the build script.' not in output
        assert (directory / 'project-convention.md').read_text() == 'Use the build script.'
        client.send(b'\x04')
        assert client.wait_exit('memory exit', 15) == 0
        print('PASS memory PTY', 'daemon' if daemon else 'foreground')
    finally:
        case.close()


if __name__ == '__main__':
    with tempfile.TemporaryDirectory(prefix='thin-memory-') as tmp:
        for remote in (False, True):
            run_memory(str(Path(sys.argv[1]).resolve()), tmp, remote)
