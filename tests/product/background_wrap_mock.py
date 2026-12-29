#!/usr/bin/env python3
"""Removing the last running job must preserve native soft wraps. Owned tmux + loopback."""
import http.server
from pathlib import Path
import shlex
import subprocess
import sys
import tempfile
import threading
import time

import background_mock as bg


WIDTH = 80
PREFIX = ''.join(f'wrap{i:04d}' for i in range(405)) + 'prefix-end'


def run(app):
    gate = threading.Event()
    job = []

    def plan(body):
        assert bg.real_users(body) == ['notice-copy']
        calls, results = bg.calls_after_last_user(body)
        if not calls:
            return bg.tool_call(0, 'bash', {'command': bg.service_command('gated'), 'background': True,
                                            'title': bg.PTY_TITLE})
        assert len(calls) == 1 and not job
        job.append(bg.require_id(bg.parse_json(results[calls[0]['id']], 'bash'), 'gated start'))
        return {'kind': 'text', 'text': PREFIX, 'tail_gate': gate}

    class Model(bg.Model):
        pass

    Model.plan = staticmethod(plan)
    with http.server.ThreadingHTTPServer(('127.0.0.1', 0), Model) as httpd, tempfile.TemporaryDirectory(dir='/tmp') as tmp:
        root = Path(tmp)
        home, project, _, _ = bg.prepare(root, 'case', f'http://127.0.0.1:{httpd.server_port}/v1')
        env = bg.owned_env(home, root)
        server = threading.Thread(target=httpd.serve_forever, daemon=True)
        server.start()
        rc = root / 'tmux.conf'
        rc.write_text('set -g status off\nset -g remain-on-exit on\n')
        base = ['tmux', '-S', str(root / 'socket'), '-f', str(rc)]
        with subprocess.Popen(base + ['-D'], env=env, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL) as emulator:
            def tm(*args):
                return subprocess.check_output(base + list(args), env=env, timeout=3, stderr=subprocess.PIPE).decode()

            def rows(*args):
                return [r.rstrip(' ') for r in tm('capture-pane', '-p', *args, '-t', 'copy').splitlines()]

            def live_tail(running):
                grid = rows()
                headers = [r for r in grid if r.strip().startswith('Background')]
                services = [r for r in grid if r.strip().startswith(bg.PTY_TITLE + ' ')]
                if not job or not any('prefix-end' in r for r in grid):
                    return False
                if running:
                    return len(headers) == len(services) == 1 and headers[0].endswith('1 active')
                return not headers and not services

            def idle():
                y, x, visible, dead = map(int, tm('display-message', '-p', '-t', 'copy',
                    '#{cursor_y} #{cursor_x} #{cursor_flag} #{pane_dead}').split())
                grid = rows()
                return visible and not dead and y < len(grid) and bg.empty_at(grid[y], x, bg.prefix(WIDTH, project.name))

            def wait(check, label):
                deadline = time.monotonic() + 6
                while not check():
                    assert emulator.poll() is None and Model.failed is None and time.monotonic() < deadline, label
                    time.sleep(.02)

            try:
                wait(lambda: (root / 'socket').exists(), 'tmux did not start')
                tm('new-session', '-d', '-s', 'copy', '-x', str(WIDTH), '-y', '24', '-c', str(project), shlex.quote(app))
                wait(idle, 'idle composer')
                tm('send-keys', '-t', 'copy', 'notice-copy', 'Enter')
                # Only the tail is visible until the final response is known.
                wait(lambda: live_tail(True), 'missing live tail or running job')
                assert not any('wrap0000' in r for r in rows('-S', '-200')), 'preview leaked into history'
                (project / 'svc-gated.marker.finish').touch(exist_ok=False)
                wait(lambda: live_tail(False), 'background rows still visible before SSE tail')
                assert not any('✓ done' in r or job[0] in r for r in rows()), 'exit notice leaked into preview'
                gate.set()
                wait(idle, 'foreground did not settle')
                # -J reads tmux's native soft-wrap flags; do not join physical rows ourselves.
                copied = rows('-J', '-S', '-200')
                answer = PREFIX + bg.GATED_TAIL
                assert copied.count(answer) == 1, 'copy lost or split the original logical paragraph'
                assert sum('wrap0000' in r or bg.GATED_TAIL in r for r in copied) == 1, 'duplicate answer fragments'
                assert not any('Background' in r or bg.PTY_TITLE in r or job[0] in r or '✓ done' in r
                               for r in copied), 'background status leaked into history'
                assert Model.requests == 2 and Model.failed is None, 'unexpected inference'
                tm('send-keys', '-t', 'copy', 'C-d')
                wait(lambda: tm('display-message', '-p', '-t', 'copy', '#{pane_dead}').strip() == '1', 'exit')
            finally:
                gate.set()
                (project / 'owned-service.lease').unlink(missing_ok=True)
                emulator.terminate()
                try:
                    emulator.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    emulator.kill()
                httpd.shutdown()
                server.join(timeout=2)
    print('PASS background wrap: active job removed silently, exact native copy, no stale rows')


if __name__ == '__main__':
    run(str(Path(sys.argv[1]).resolve()))
