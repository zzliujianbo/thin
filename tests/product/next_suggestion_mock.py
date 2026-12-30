#!/usr/bin/env python3
"""Post-turn proposals: real SSH-style terminal, private HOME and owned HTTP only."""
import json
from pathlib import Path
import sys
import tempfile
import threading
from unittest.mock import patch

import daemon_mock as harness
from suggestion_fixture import parse_suggestion_input


QUESTION = 'Check the owned relay for packet loss.'
OTHER_GOAL = 'Check the owned relay for latency regressions.'
ANSWER = 'The owned relay configuration is ready for a test.'
OFFER = 'Test the relay in both directions [IPv4].'
SECOND_ANSWER = 'Both directions passed the owned test.'
NEW_TURN = 'Start a different check.'
LAST_ANSWER = 'There is nothing left to check.'


def prior_turn(question, answer):
    return [dict(role='user', text=question, during_turn=False),
            dict(role='assistant', text=answer, during_turn=False)]


class Server(harness.ModelFixture):
    def __init__(self, goal):
        super().__init__(None)
        self.goal = goal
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
                assert 1 <= n <= 3 and users == [self.goal, OFFER, NEW_TURN][:n], 'unexpected submitted text'
                self.emit(h, harness.text_answer([ANSWER, SECOND_ANSWER, LAST_ANSWER][n-1]))
                return
            messages = body['messages']
            assert [m['role'] for m in messages] == ['system', 'user']
            assert messages[0]['content'].startswith('Suggest a next user message for Thin.')
            data = parse_suggestion_input(messages[1]['content'])
            with self.lock:
                self.proposals.append(data)
                n = len(self.proposals)
            first = prior_turn(self.goal, ANSWER)
            assert 1 <= n <= 3 and data == [
                dict(question=self.goal, answer=ANSWER, history=[]),
                dict(question=OFFER, answer=SECOND_ANSWER, history=first),
                dict(question=NEW_TURN, answer=LAST_ANSWER, history=first + prior_turn(OFFER, SECOND_ANSWER)),
            ][n-1], f'unexpected public history or current turn in suggestion {n}'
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


def run(app, root, daemon, goal):
    case = harness.Case(app, root, 'suggestion-' + ('daemon' if daemon else 'foreground'))
    server = Server(goal)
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
        # Diagnostics belong to the attaching frontend, even with an existing daemon.
        env = case.workspace.env()
        if daemon:
            env['THIN_SUGGESTION_DEBUG'] = '1'
        with patch.object(case.workspace, 'env', return_value=env):
            client = case.client(case.workspace.home, 'prompt')
        def wait(check, label, start=0):
            client.pump_until(lambda: client.frame_after(start) and check(), label, 15, guard=server.check)
        def line():
            return ''.join(client.screen.grid[client.screen.row]).rstrip()
        def visible():
            return '\n'.join(''.join(row).rstrip() for row in client.screen.grid)
        def generating():
            return (client.screen.row > 0 and
                    any(''.join(client.screen.grid[client.screen.row - 1]).rstrip() == 'Suggestion ' + ch
                        for ch in harness.SPINNERS))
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
        client.send_line(goal)
        wait(lambda: server.arrived.is_set() and client.screen.idle()
             and generating(), 'idle while generating', first_turn)
        initial = ''.join(client.screen.grid[client.screen.row - 1])
        wait(lambda: generating() and ''.join(client.screen.grid[client.screen.row - 1]) != initial,
             'suggestion spinner advances while the composer stays idle')
        assert client.screen.idle() and sum(visible().count(ch) for ch in harness.SPINNERS) == 1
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
        reason = 'Suggestion skipped: no clear follow-up.'
        if daemon:
            wait(lambda: reason in visible(), 'client opted into a local diagnostic for null')
        else:
            assert reason.encode() not in client.capture
        assert b'This obsolete suggestion' not in client.capture and len(server.proposals) == 3
        # Do not let the temporary effort footer mask the suggestion lifecycle above.
        for level in ('high', 'off'):
            key(b'\x1b[Z', lambda: configured() and client.screen.row > 0 and
                ''.join(client.screen.grid[client.screen.row - 1]).rstrip(' ') == 'Thinking: ' + level,
                'fresh effort footer: ' + level)
        assert server.count() == 3 and len(server.proposals) == 3
        client.send(b'\x04')
        assert client.wait_exit('suggestion exit', 15) == 0
        return server.proposals[1]
    finally:
        server.release.set()
        server.release_stale.set()
        case.close()


def cold_resume(app, root):
    """A ready proposal survives both foreground exit and a worker restart."""
    case = harness.Case(app, root, 'suggestion-cold')
    home = case.workspace.home
    server = case.model = Server(QUESTION)
    server.release.set()
    try:
        harness.write_config(home, server.start())
        for step in ('initial', 'foreground', 'daemon', 'restarted'):
            if step in ('daemon', 'restarted'):
                case.start_daemon('service-' + step)
            client = case.spawn([] if step == 'initial' else ['--continue'], home, step)
            if step == 'initial':
                client.pump_until(client.screen.idle, 'initial composer', 12, guard=server.check)
                client.send_line(QUESTION)

            def proposal(adopted=False):
                screen = client.screen
                prefix = screen.prefix()
                return (''.join(screen.grid[screen.row]).rstrip() == prefix + OFFER and
                        screen.col == len(prefix) + (len(OFFER) if adopted else 0))

            client.pump_until(proposal, 'ready proposal ' + step, 12, guard=server.check)
            assert harness.checkpoint_contains(home, OFFER), 'proposal missing before normal shutdown'
            client.send(b'\t')
            client.pump_until(lambda: proposal(True), 'Tab fills the restored draft', 12, guard=server.check)
            client.send(b'\x15')
            client.pump_until(proposal, 'cleared draft restores placeholder', 12, guard=server.check)
            client.send(b'\x04')
            assert client.wait_exit('exit ' + step, 12) == 0
            if step in ('daemon', 'restarted'):
                harness.stop_daemon(case)
            server.check()
            assert server.count() == 1 and len(server.proposals) == 1, 'resume issued a new request'
        print('PASS saved suggestion: foreground resume, daemon restart, editable Tab, no extra HTTP')
    finally:
        case.close()


def distinct_route(app, root):
    """Real daemon control path, two separate accounts, and one rejected opt-in route."""
    name = 'follow-up-small'
    key = 'fictional-second-account'
    warning = 'Suggestion skipped: selected model is unavailable.'
    case = harness.Case(app, root, 'suggestion-distinct-route')
    primary = case.model = harness.ModelFixture(lambda _: harness.text_answer(ANSWER))

    class Secondary(harness.ModelFixture):
        def handle(self, h):
            try:
                assert h.path == '/v1/chat/completions' and h.headers['Authorization'] == 'Bearer ' + key
                body = json.loads(h.rfile.read(int(h.headers['Content-Length'])))
                assert body['model'] == name and not body.get('tools') and body['stream']
                assert [m['role'] for m in body['messages']] == ['system', 'user']
                assert body['messages'][0]['content'].startswith('Suggest a next user message for Thin.')
                with self.lock:
                    self.bodies.append(body)
                    n = len(self.bodies)
                assert 1 <= n <= 2 and parse_suggestion_input(body['messages'][1]['content']) == dict(
                    question=[QUESTION, NEW_TURN][n-1], answer=ANSWER,
                    history=[] if n == 1 else prior_turn(QUESTION, ANSWER))
                if n == 1:
                    self.emit(h, harness.text_answer(json.dumps({'suggestion': OFFER})))
                else:
                    # Typed HTTP failure, no provider prose to classify or display.
                    h.send_response(404); h.send_header('Content-Length', '0'); h.end_headers()
            except Exception as error:
                self.failed = error
                h.send_error(500)

    secondary = Secondary(None)
    try:
        path, _ = harness.write_config(case.workspace.home, primary.start())
        config = json.loads(path.read_text())
        config['llm']['providers']['other'] = {'base_url': secondary.start(), 'api_key': key,
            'models': {name: {'protocol': 'chat', 'context_tokens': 32768}}}
        path.write_text(json.dumps(config))  # old configs default to the main task
        case.start_daemon()
        client = case.client(case.workspace.home, 'separate-route')
        def check():
            primary.check(); secondary.check()
        def wait(mark, predicate, label):
            client.pump_until(lambda: client.frame_after(mark) and predicate(), label, 15, guard=check)
        def screen():
            return '\n'.join(''.join(row).rstrip() for row in client.screen.grid)
        wait(0, lambda: harness.MODEL in screen(), 'active selection')
        def send(data, predicate, label):
            mark = client.mark(); client.send(data); wait(mark, predicate, label)
        send(b'/settings\r', lambda: '> Auto compaction' in screen(), 'initial settings')
        for label in ('Command timeout', 'Request timeout', 'Image model', 'Proxy', 'Suggestion model'):
            send(b'\x1b[B', lambda: '> ' + label in screen(), 'select ' + label)
        send(b'\r', lambda: '> Use current task model' in screen(), 'default follows main task')
        send(name.encode(), lambda: '> other/' + name in screen(), 'filter logged-in models')
        send(b'\r', lambda: '> Suggestion model' in screen() and json.loads(path.read_text()).get('suggestion', {}).get('model') == 'other/' + name, 'persist independent choice')
        assert json.loads(path.read_text())['llm']['default'] == 'owned/' + harness.MODEL
        send(b'\x1b', lambda: 'Suggestion model' not in screen() and client.screen.idle(), 'exit settings')
        assert primary.count() == secondary.count() == 0
        client.send_line(QUESTION)
        wait(0, lambda: OFFER in screen() and ANSWER in screen(), 'separate proposal does not replace main answer')
        assert harness.checkpoint_contains(case.workspace.home, OFFER)
        mark = client.mark()
        client.send_line(NEW_TURN)
        wait(mark, lambda: warning in screen(), 'missing explicit model warns in conversation')
        assert warning not in ''.join(client.screen.grid[client.screen.row - 1]), 'warning shown only in footer'
        assert client.screen.idle() and ANSWER in screen()
        assert harness.checkpoint_contains(case.workspace.home, OFFER) is None
        assert OFFER not in json.dumps(primary.snapshot()), 'unsubmitted suggestion entered the next request'
        client.send(b'\x04'); assert client.wait_exit('two-route exit', 12) == 0
        check()
        assert primary.count() == secondary.count() == 2 and primary.suggestions.count == 0, 'unexpected fallback or retry'
    finally:
        secondary.stop()
        case.close()


if __name__ == '__main__':
    with tempfile.TemporaryDirectory(prefix='thin-next-prompt-') as root:
        app = str(Path(sys.argv[1]).resolve())
        # Reuse the two existing PTYs: identical second exchange, only the earlier goal changes.
        a = run(app, Path(root), False, QUESTION)
        b = run(app, Path(root), True, OTHER_GOAL)
        assert a['question'] == b['question'] == OFFER and a['answer'] == b['answer'] == SECOND_ANSWER
        assert a['history'] != b['history'], 'different prior goals must reach the suggestion model'
        print('PASS suggestion history: same latest exchange, distinct prior goals, no current-turn duplication')
        cold_resume(app, Path(root))
        distinct_route(app, Path(root))
    print('PASS suggestion PTY: independent request, editable draft, reusable placeholder, Tab never submits')
