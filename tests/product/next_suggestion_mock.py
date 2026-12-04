#!/usr/bin/env python3
"""Post-turn proposals: real SSH-style terminal, private HOME and owned HTTP only."""
import json
from pathlib import Path
import sys
import tempfile
import threading

import daemon_mock as harness


QUESTION = 'Check the owned relay.'
ANSWER = 'The owned relay configuration is ready for a test.'
OFFER = 'Test the relay in both directions [IPv4].'
SECOND_ANSWER = 'Both directions passed the owned test.'
NEW_TURN = 'Start a different check.'
LAST_ANSWER = 'There is nothing left to check.'


class Server(harness.ModelFixture):
    def __init__(self):
        super().__init__(None)
        self.proposals = []
        self.release = threading.Event()
        self.arrived = threading.Event()
        self.release_stale = threading.Event()

    def handle(self, h):
        try:
            size = int(h.headers['Content-Length'])
            assert 0 < size <= 512 * 1024
            body = json.loads(h.rfile.read(size))
            assert h.path == '/v1/chat/completions' and body['stream'] is True
            assert h.headers['Authorization'] == 'Bearer ' + harness.KEY and body['model'] == harness.MODEL
            if body.get('tools'):
                users = harness.real_users(body)
                with self.lock:
                    self.bodies.append(body)
                    n = len(self.bodies)
                assert 1 <= n <= 3 and users == [QUESTION, OFFER, NEW_TURN][:n], 'unexpected submitted text'
                self.emit(h, harness.text_answer([ANSWER, SECOND_ANSWER, LAST_ANSWER][n-1]))
                return
            messages = body['messages']
            assert [m['role'] for m in messages] == ['system', 'user']
            assert messages[0]['content'].startswith('Suggest a next user message for Thin.')
            data = json.loads(messages[1]['content'])
            with self.lock:
                self.proposals.append(data)
                n = len(self.proposals)
            assert 1 <= n <= 3 and data == [dict(question=QUESTION, answer=ANSWER),
                                            dict(question=OFFER, answer=SECOND_ANSWER),
                                            dict(question=NEW_TURN, answer=LAST_ANSWER)][n-1]
            if n == 1:
                self.arrived.set()
                assert self.release.wait(20), 'suggestion response was never released'
            if n == 2:
                assert self.release_stale.wait(20), 'stale response was never released'
                try:
                    self.emit(h, harness.text_answer(json.dumps({'suggestion': 'This obsolete suggestion must not appear.'})))
                except (BrokenPipeError, ConnectionResetError):
                    pass  # New task canceled this particular request.
            else:
                self.emit(h, harness.text_answer(json.dumps({'suggestion': OFFER if n == 1 else None})))
        except Exception as e:
            self.failed = e
            try:
                h.send_error(500)
            except OSError:
                pass


def run(app, root, daemon):
    case = harness.Case(app, root, 'suggestion-' + ('daemon' if daemon else 'foreground'))
    server = Server()
    case.model = server
    try:
        harness.write_config(case.workspace.home, server.start())
        # This case needs a free status row; a persistent capability warning
        # correctly takes precedence for providers with unknown thinking levels.
        path = case.workspace.home / '.thin' / 'config.json'
        config = json.loads(path.read_text())
        config['llm']['reasoning_effort'] = 'off'
        config['llm']['providers']['owned']['models'][harness.MODEL]['reasoning'] = {
            'format': 'standard', 'map': {'off': 'none', 'high': 'high'}}
        path.write_text(json.dumps(config))
        if daemon:
            case.start_daemon()
        client = case.client(case.workspace.home, 'prompt')
        def wait(check, label, start=0):
            client.pump_until(lambda: client.frame_after(start) and check(), label, 15, guard=server.check)
        def line():
            return ''.join(client.screen.grid[client.screen.row]).rstrip()
        def visible():
            return '\n'.join(''.join(row).rstrip() for row in client.screen.grid)
        def generating():
            if client.screen.row > 0:
                hint = ''.join(client.screen.grid[client.screen.row - 1]).rstrip()
                for ch in harness.SPINNERS:
                    if hint == 'Prompt ' + ch:
                        return ch
            return None
        def editor(text, *, placeholder=False):
            decoration = client.screen.prefix()
            return (line() == decoration + text and
                    client.screen.col == len(decoration) + (0 if placeholder else len(text)))
        def proposal():
            return editor(OFFER, placeholder=True)
        def key(data, check, label):
            start = client.mark()
            client.send(data)
            wait(check, label, start)
        def configured():
            row = ''.join(client.screen.grid[client.screen.row])
            return harness.empty_at(row, client.screen.col, client.screen.prefix())
        wait(configured, 'initial configured composer')
        first_turn = client.mark()
        client.send_line(QUESTION)
        wait(lambda: server.arrived.is_set() and client.screen.idle()
             and generating(), 'idle while generating', first_turn)
        first_dot = generating()
        wait(lambda: client.screen.idle() and generating() not in (None, first_dot),
             'Prompt label stays put while its spinner advances', client.mark())
        key(b'my draft', lambda: editor('my draft'), 'typing while generating')
        server.release.set()
        wait(lambda: editor('my draft') and not generating(),
             'late offer does not replace draft')
        key(b'\x15', proposal, 'suggestion appears when cleared')
        key(b'\r', proposal, 'empty Enter does not adopt')
        key(b'\t', lambda: editor(OFFER), 'Tab adopts')
        assert server.count() == 1 and len(server.proposals) == 1
        key(b'\x15', proposal, 'deleting adopted text restores same placeholder')
        key(b'\t', lambda: editor(OFFER), 'Tab adopts again')
        key(b'\r', lambda: len(server.proposals) == 2 and SECOND_ANSWER in visible()
            and client.screen.idle() and generating(), 'explicit submit only')
        assert server.count() == 2
        client.send_line(NEW_TURN)
        wait(lambda: server.count() == 3 and LAST_ANSWER in visible(), 'new turn does not wait for an older suggestion')
        server.release_stale.set()
        wait(lambda: len(server.proposals) == 3 and client.screen.idle() and not generating() and configured(),
             'structured null leaves the current composer empty')
        assert b'This obsolete suggestion' not in client.capture and len(server.proposals) == 3
        # Do not let the temporary effort footer mask the suggestion lifecycle above.
        for level in ('high', 'off'):
            key(b'\x1b[Z', lambda: configured() and client.screen.row > 0 and
                ''.join(client.screen.grid[client.screen.row - 1]).rstrip(' ') == 'Thinking: ' + level,
                'fresh effort footer: ' + level)
        assert server.count() == 3 and len(server.proposals) == 3
        client.send(b'\x04')
        assert client.wait_exit('suggestion exit', 15) == 0
    finally:
        server.release.set()
        server.release_stale.set()
        case.close()


if __name__ == '__main__':
    with tempfile.TemporaryDirectory(prefix='thin-next-prompt-') as root:
        for daemon in (False, True):
            run(str(Path(sys.argv[1]).resolve()), Path(root), daemon)
    print('PASS suggestion PTY: independent request, editable draft, reusable placeholder, Tab never submits')
