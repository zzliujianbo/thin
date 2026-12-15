"""Exercise /q through a real PTY and an owned, gated Chat stream."""
import json
import os
import sys
import tempfile
import threading

import daemon_fixture as harness


def stream(handler, release, first, rest):
    handler.send_response(200)
    handler.send_header('Content-Type', 'text/event-stream')
    handler.send_header('Connection', 'close')
    handler.close_connection = True
    handler.end_headers()

    def send(delta, finish=None):
        event = {'choices': [{'index': 0, 'delta': delta, 'finish_reason': finish}]}
        handler.wfile.write(b'data: ' + json.dumps(event).encode() + b'\n\n')
        handler.wfile.flush()

    send({'reasoning_content': 'private-thought'})
    send({'content': first})
    assert release.wait(25), 'first fragment was never painted'
    if rest is None:
        # Connection ends after provisional text without a successful stop.
        return
    send({'content': rest})
    send({}, 'stop')
    handler.wfile.write(b'data: [DONE]\n\n')


def run(app, base, daemon):
    case = harness.Case(app, base, 'daemon' if daemon else 'foreground')
    release = threading.Event()
    finish = threading.Event()
    questions = []
    end_paragraph = threading.Event()
    disconnect = threading.Event()
    try:
        class Server(harness.ModelFixture):
            def emit(self, handler, value):
                if value.get('text') == 'slow-paragraph':
                    stream(handler, end_paragraph, 'paragraph-open', ' paragraph-end')
                else:
                    super().emit(handler, value)

        def main_request(body):
            assert body.get('reasoning_effort') == 'high', list(body)
            assert 'probe-' not in json.dumps(body) and 'part-one' not in json.dumps(body)
            if harness.real_users(body)[-1] == 'check-file':
                if not harness.tool_history(body)[0]:
                    return harness.tool_call('file1', 'read_file', {'path': 'data.txt'})
                assert finish.wait(35), 'main task was not released'
                return harness.text_answer('main-done')
            return harness.text_answer('slow-paragraph')

        def quick_reply(handler, body):
            if 'one-off question' not in body['messages'][0]['content']:
                return False
            assert not body.get('tools')
            assert body.get('reasoning_effort') == 'high', list(body)
            assert [m['role'] for m in body['messages']] == ['system', 'user']
            query = json.loads(body['messages'][-1]['content'])
            questions.append(query['question'])
            context = query['context']
            assert len(context.encode()) <= 8192
            assert all(fragment not in context for fragment in
                       ('probe-', 'private-thought', 'part-one', 'only-in-file', 'data.txt'))
            if query['question'] == 'probe-first':
                assert not context
                stream(handler, release, 'part-one', ' part-two')
            elif query['question'] == 'probe-disconnect':
                stream(handler, disconnect, 'unconfirmed ' + harness.KEY[:-4], None)
            else:
                if query['question'] == 'probe-during':
                    assert 'check-file' in context and 'Tool: read' in context, context
                case.model.emit(handler, harness.text_answer('answer-' + query['question'][6:]))
            return True

        case.model = Server(main_request)
        harness.write_config(case.workspace.home, case.model.start())
        case.model.quick_reply = quick_reply
        path = case.workspace.home / '.thin' / 'config.json'
        config = json.loads(path.read_text())
        config['llm']['reasoning_effort'] = 'high'
        config['llm']['providers']['owned']['models'][harness.MODEL]['reasoning'] = {
            'format': 'standard', 'map': {'off': 'none', 'high': 'high'}}
        path.write_text(json.dumps(config))
        if daemon:
            case.start_daemon()
        cwd = case.workspace.root / 'test'
        cwd.mkdir()
        (cwd / 'data.txt').write_text('only-in-file\n')
        client = case.client(cwd, 'first')

        def wait(check, label):
            client.pump_until(check, label, 12, guard=case.model.check)

        def rows():
            return [r.rstrip() for r in client.screen.visible_rows()]

        def recall(key, expected):
            mark = client.mark()
            client.send(key)
            screen = client.screen
            wait(lambda: client.frame_after(mark) and
                 ''.join(screen.grid[screen.row]).rstrip() == (screen.prefix() + expected).rstrip(),
                 'recall ' + repr(expected))

        wait(lambda: client.idle_after(0), 'initial composer')
        client.send_line('/q probe-first')
        wait(lambda: '   part-one' in rows(), 'incremental answer')
        assert 'part-two' not in client.screen_text()
        assert 'private-thought' not in client.text()
        quick_style = '\x1b[38;5;43m\x1b[3m'
        assert quick_style + '/q probe-first' in client.text()
        assert quick_style + '   part-one' in client.text()
        release.set()
        wait(lambda: '   part-one part-two' in rows(), 'complete answer')
        assert quick_style + '   part-one part-two' in client.text()
        client.send_line('/q probe-second')
        wait(lambda: '   answer-second' in rows(), 'second question')
        screen = rows()
        pos = screen.index('/q probe-first')
        assert screen[pos - 1:pos + 6] == [
            '', '/q probe-first', '   part-one part-two', '',
            '/q probe-second', '   answer-second', ''], screen
        assert 'Welcome back' not in '\n'.join(screen[pos:])
        assert case.model.count() == 0
        recall(b'unsent\x01\x1b[A', '/q probe-second')
        recall(b'\x1b[A', '/q probe-first')
        recall(b'\x1b[B', '/q probe-second')
        recall(b'\x1b[B', 'unsent')
        recall(b'\x05\x15', '')
        client.send_line('check-file')
        wait(lambda: case.model.count() == 2, 'main task waiting after a tool')
        client.send_line('/q probe-during')
        wait(lambda: '   answer-during' in rows(), 'quick answer during main task')
        assert 'main-done' not in client.screen_text()
        assert case.model.count() == 2
        finish.set()
        wait(lambda: 'main-done' in client.screen_text() and client.screen.idle(), 'main completion')
        screen = rows()
        pos = screen.index('/q probe-during')
        assert screen[pos - 1:pos + 3] == ['', '/q probe-during', '   answer-during', ''], screen
        assert screen[pos + 3] == 'main-done', screen
        assert questions == ['probe-first', 'probe-second', 'probe-during']
        recall(b'\x1b[A', '/q probe-during')
        recall(b'\x1b[A', 'check-file')
        recall(b'\x1b[B', '/q probe-during')
        recall(b'\x1b[B', '')
        client.send_line('next-turn')
        wait(lambda: 'paragraph-open' in client.screen_text(), 'open main paragraph')
        for word in ('third', 'fourth'):
            client.send_line('/q probe-' + word)
            wait(lambda: '   answer-' + word in rows(), 'independent answer within paragraph')
        end_paragraph.set()
        wait(lambda: 'paragraph-end' in client.screen_text() and client.screen.idle(), 'end paragraph')
        screen = rows()
        pos = screen.index('/q probe-third')
        assert 'paragraph-open paragraph-end' in screen[pos - 2], screen
        assert screen[pos - 1:pos + 6] == [
            '', '/q probe-third', '   answer-third', '',
            '/q probe-fourth', '   answer-fourth', ''], screen
        client.send_line('/q probe-disconnect')
        wait(lambda: 'unconfirmed' in client.screen_text(), 'provisional answer before disconnect')
        disconnect.set()
        wait(lambda: 'Quick answer unavailable.' in client.screen_text(), 'failed stream')
        assert harness.KEY[:-4] not in client.text()
        assert 'unconfirmed' not in client.screen_text()
        client.send_line('/q probe-retry')
        wait(lambda: '   answer-retry' in rows(), 'recovery after failed stream')
        assert case.model.count() == 3
        client.send(b'\x04')
        client.wait_exit('exit')
        client = case.spawn(['-c'], cwd, 'resume')
        wait(lambda: 'main-done' in client.screen_text() and client.screen.idle(), 'resume session')
        recall(b'\x1b[A', 'next-turn')
        recall(b'\x1b[B', '')
        assert not any(marker in client.text() for marker in ('probe-', 'part-one', 'answer-during'))
        client.send(b'\x04')
        client.wait_exit('exit resumed')
        case.model.check()
    finally:
        release.set()
        finish.set()
        end_paragraph.set()
        disconnect.set()
        case.close()


if __name__ == '__main__':
    with tempfile.TemporaryDirectory(prefix='thin-quick-') as base:
        for daemon in (False, True):
            run(os.path.abspath(sys.argv[1]), base, daemon)
