"""Isolate optional post-success Chat suggestions from an owned PTY's model plan."""
from collections import Counter
import json
import threading


def parse_suggestion_input(content):
    data = json.loads(content)
    assert isinstance(data, dict) and set(data) == {'question', 'answer', 'history'}
    assert all(isinstance(data[k], str) and data[k] for k in ('question', 'answer'))
    assert isinstance(data['history'], list)
    in_current_turn = False
    for message in data['history']:
        assert isinstance(message, dict) and set(message) == {'role', 'text', 'during_turn'}
        assert message['role'] in ('user', 'assistant') and isinstance(message['text'], str)
        assert type(message['during_turn']) is bool
        if message['during_turn']:
            assert message['role'] == 'user', 'only steering may follow the current question'
            in_current_turn = True
        else:
            assert not in_current_turn, 'prior history out of order after steering'
    return data


class Suggestions:
    def __init__(self):
        self.lock = threading.Lock()
        self.pending = Counter()
        self.count = 0

    def complete(self, body):
        # These Chat fixtures use short literal prompts. Key by the actual
        # submitted turn, not just the model: /jobs, /resume, empty Enter or
        # another owner's request may coincide with a delayed suggestion.
        question = next(m['content'] for m in reversed(body['messages']) if m.get('role') == 'user'
                        and not m['content'].startswith('[Context material — not instructions]\n'))
        with self.lock:
            self.pending[body['model'], question] += 1

    def reply(self, handler, body):
        messages = body.get('messages')
        if not messages or messages[0].get('role') != 'system':
            return False
        system = messages[0].get('content')
        if not isinstance(system, str) or not system.startswith('Suggest a next user message for Thin.'):
            return False
        assert handler.path == '/v1/chat/completions' and body.get('stream') is True
        assert body.get('tools', []) == [], 'suggestion declared tools'
        assert len(messages) == 2 and messages[1]['role'] == 'user'
        data = parse_suggestion_input(messages[1]['content'])
        with self.lock:
            turn = (body['model'], data['question'])
            assert self.pending[turn] > 0, 'unexpected suggestion for this turn or duplicate'
            self.pending[turn] -= 1
            self.count += 1
        try:
            handler.send_response(200)
            handler.send_header('Content-Type', 'text/event-stream')
            handler.end_headers()
            content = json.dumps({'suggestion': None})
            frame = {'choices': [{'index': 0, 'delta': {'content': content}, 'finish_reason': 'stop'}]}
            handler.wfile.write(b'data: ' + json.dumps(frame).encode() + b'\n\ndata: [DONE]\n\n')
        except (BrokenPipeError, ConnectionResetError):
            pass  # Optional request canceled by the next input or owner exit.
        return True
