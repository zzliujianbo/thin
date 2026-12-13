"""Project memory, using only a private project, a real PTY and loopback chat."""
from pathlib import Path
import sys
import tempfile
from unittest.mock import patch

import daemon_mock as h


def run_memory(app, root, daemon):
    case = h.Case(app, root, 'memory-' + ('daemon' if daemon else 'foreground'))
    home = case.workspace.home
    model = case.model = h.ModelFixture(lambda _: h.text_answer('Synthetic reply.'))
    try:
        h.write_config(home, model.start())
        directory = home / '.thin' / 'memory'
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
        client.send(b'\x04')
        assert client.wait_exit('memory exit', 15) == 0
        print('PASS memory PTY', 'daemon' if daemon else 'foreground')
    finally:
        case.close()


if __name__ == '__main__':
    with tempfile.TemporaryDirectory(prefix='thin-memory-') as tmp:
        for remote in (False, True):
            run_memory(str(Path(sys.argv[1]).resolve()), tmp, remote)
