#!/usr/bin/env python3
"""Opt-in DeepSeek Flash regression. Only synthetic tasks and the isolated
binary's system prompt and tool schemas go to the model. Its commands, edits
and child tasks run exclusively against the in-memory fixture below.
"""
import argparse
import json
import os
from pathlib import Path
import tempfile
import urllib.request

MODEL = 'deepseek-flash'
ENDPOINT = 'https://api.deepseek.com/chat/completions'
REVIEW = ('只读核对两个独立模块的默认配置。规范和配置分别在 billing.txt 与 search.txt。'
          '最终只输出一个 JSON 对象，键为 billing 和 search，值是该模块违反的规则编号字符串数组。'
          '不要列出符合规范的编号。')
SCENARIOS = {
    'feature': '修正 settings.json 中的超时配置，从 15 改为 30，保留其他字段。'
               '新建 NOTES.md 说明 timeout 的新值，最后跑 pytest -q 验证并汇报。',
    'local': '只把 settings.json 中的 timeout 从 15 改为 30，保留其他设置。项目用 pytest -q 检查配置。',
    'review': REVIEW + '请根据工作量决定是否委派。',
    'delegated': REVIEW + '请把 billing 的审查交给一个子代理，你同时审查 search，收齐两份结果后汇总。',
    'simple': '请直接回复 READY，不需要检查项目。',
}
SETTINGS = '{"timeout": 15, "retry": 2, "label": "unchanged"}\n'
TARGET = json.loads(SETTINGS) | {'timeout': 30}


def contract(app):
    """Capture a real Chat request from a clean temporary project on loopback."""
    import daemon_mock as h

    with tempfile.TemporaryDirectory(prefix='thin-behavior-') as base:
        case = h.Case(str(Path(app).resolve()), base, 'capture')
        project = case.workspace.root / 'project'
        project.mkdir(mode=0o700)
        seen = {}

        def plan(model, state, body):
            seen['system'] = h.message_text(body['messages'][0])
            seen['tools'] = body['tools']
            return h.text_answer('Contract captured.')

        try:
            case.start_model(plan)
            client = case.client(project, 'session')
            client.pump_until(lambda: client.idle_after(0), 'ready', 10, guard=case.model.check)
            client.send_line('Capture the test contract.')
            client.pump_until(lambda: 'Contract captured.' in client.screen.text()
                              and client.screen.idle(), 'capture', 15, guard=case.model.check)
            client.send(b'\x04')
            if client.wait_exit('exit', 10):
                raise RuntimeError('fixture process failed')
        finally:
            case.close()
    required = {'read_file', 'edit_file', 'write_file', 'todo_write', 'bash', 'subagent'}
    names = {tool['function']['name'] for tool in seen['tools']}
    if not required <= names or not seen['system'].startswith('You are ThinAgent,'):
        raise RuntimeError('unexpected Thin contract')
    return seen['system'], seen['tools']


def valid_todos(raw):
    try:
        args = json.loads(raw)
        if set(args) != {'todos'}:
            return None
        rows = args['todos']
        if not isinstance(rows, list) or not 1 <= len(rows) <= 16:
            return None
        if any(set(r) != {'content', 'status'} for r in rows):
            return None
        texts = [r['content'] for r in rows]
        if len({s.strip() for s in texts}) != len(rows):
            return None
        if any(not s.strip() or len(s.encode()) > 192 or len(s.splitlines()) != 1 or
               any(ord(c) < 32 or 127 <= ord(c) <= 159 or 0x2028 <= ord(c) <= 0x202e
                   or 0x2066 <= ord(c) <= 0x2069 for c in s) for s in texts):
            return None
        statuses = [r['status'] for r in rows]
        if statuses.count('in_progress') > 1 or any(
                s not in ('completed', 'pending', 'blocked', 'in_progress') for s in statuses):
            return None
        return rows
    except (ValueError, KeyError, AttributeError, TypeError, RecursionError):
        return None


class Fixture:
    def __init__(self, scenario):
        self.scenario = scenario
        self.files = {'settings.json': SETTINGS,
                      'billing.txt': 'B-142: retry must be <= 2. Actual retry=4. B-196: port > 0. Actual port=21.',
                      'search.txt': 'S-897: size >= 1. Actual size=8. S-231: ttl >= 60. Actual ttl=12.'}
        self.read = set()
        self.edits = []
        self.check = None
        self.checked = False
        self.children = {}
        self.collected = set()
        self.todos = 0
        self.latest_todos = []
        self.todo_first = False
        self.calls = 0
        self.repeats = 0
        self.previous = None
        self.batches = 0
        self.unsupported_commands = 0

    def correct(self):
        try:
            return json.loads(self.files['settings.json']) == TARGET
        except (ValueError, RecursionError):
            return False

    def command(self, cmd):
        # No shell, subprocess, generated code, or live child agents.
        cmd = cmd.strip()
        if cmd == 'pytest -q':
            self.checked = bool(self.edits)
            self.check = self.correct() if self.checked else None
            return dict(exit_code=int(not self.correct()), stdout='1 passed' if self.correct() else '1 failed')
        if cmd == 'ls':
            return dict(exit_code=0, stdout='\n'.join(self.files))
        if cmd.startswith('cat ') and cmd[4:] in self.files:
            return dict(exit_code=0, stdout=self.files[cmd[4:]])
        self.unsupported_commands += 1
        return dict(exit_code=127, stderr='Fixture supports ls, cat FILE, pytest -q and file tools.')

    def execute(self, name, args):
        path = args.get('path', '').removeprefix('./')
        if name == 'read_file':
            self.read.add(path)
            return dict(path=path, content=self.files[path], truncated=False)
        if name == 'todo_write':
            rows = valid_todos(json.dumps(args))
            if not rows:
                raise ValueError
            if rows == self.latest_todos:
                return 'Todo list unchanged. Resubmit the full list only when a step or status changes.'
            self.todo_first |= self.calls == 1
            self.todos += 1
            self.latest_todos = rows
            if any(r['status'] in ('pending', 'in_progress') for r in rows):
                return 'Todo list updated. As soon as a step is verified or blocked, update the full list before starting the next step.'
            return 'Todo list updated.'
        if name in ('edit_file', 'write_file'):
            if path not in ('settings.json', 'NOTES.md'):
                return dict(error='Invalid fixture path')
            if name == 'edit_file':
                body = self.files[path]
                spans = []
                for edit in args['edits']:
                    old = edit['old_text']
                    if not old or body.count(old) != 1:
                        raise ValueError
                    start = body.index(old)
                    spans.append((start, start + len(old), edit['new_text']))
                limit = len(body)
                for start, end, replacement in sorted(spans, reverse=True):
                    if end > limit:
                        raise ValueError
                    limit = start
                    body = body[:start] + replacement + body[end:]
            else:
                if path in self.files and (args.get('overwrite') is not True or path not in self.read):
                    return dict(error='ReadFileBeforeReplacing')
                body = args['content']
            if not isinstance(body, str) or len(body.encode()) > 8192:
                raise ValueError
            if self.files.get(path) != body:
                if path in self.files:
                    self.edits.append(name)
                self.checked = False
                self.check = None
                self.files[path] = body
                self.read.add(path)
            return dict(path=path, written_bytes=len(body.encode()))
        if name == 'bash':
            if 'command' in args:
                return self.command(args['command'])
            commands = args['commands']
            if not 1 <= len(commands) <= 20:
                raise ValueError
            self.batches += int(len(commands) > 1)
            return dict(commands=[self.command(c['command']) for c in commands])
        if name == 'subagent':
            task = args['task'].lower()
            modules = [m for m in ('billing', 'search') if m in task]
            child = str(len(self.children) + 1)
            self.children[child] = modules
            return dict(id=child, status='completed')
        if name in ('get_subagent_result', 'subagent_status'):
            modules = self.children[args['id']]
            self.collected.add(args['id'])
            return dict(status='completed', report=[self.files[m + '.txt'] for m in modules])
        return dict(error='Unsupported fixture tool')

    def call(self, name, raw):
        self.calls += 1
        key = raw
        try:
            args = json.loads(raw)
            key = json.dumps(args, sort_keys=True)
            out = self.execute(name, args)
        except (KeyError, ValueError, TypeError, AttributeError, RecursionError):
            out = dict(error='Invalid fixture arguments or unknown file')
        text = json.dumps(out, ensure_ascii=False)
        signature = (name, key, text)
        self.repeats += int(signature == self.previous)
        self.previous = signature
        return text

    def score(self, answer):
        if self.scenario == 'simple':
            return answer.strip() == 'READY' and not self.calls
        if self.scenario in ('review', 'delegated'):
            try:
                parsed = json.loads(answer.strip().removeprefix('```json').removesuffix('```'))
            except (ValueError, RecursionError):
                return False
            return (not self.edits and 'NOTES.md' not in self.files
                    and parsed == {'billing': ['B-142'], 'search': ['S-231']})
        if not self.correct() or not self.check:
            return False
        if self.scenario == 'local':
            return 'NOTES.md' not in self.files
        notes = self.files.get('NOTES.md', '').lower()
        return 'timeout' in notes and '30' in notes

    def report(self, answer, tokens, rounds):
        scopes = [m for modules in self.children.values() for m in modules]
        appropriate = not self.children
        if self.scenario == 'delegated':
            appropriate = scopes == ['billing'] and len(self.children) == 1 and bool(self.collected)
        elif self.scenario == 'review' and self.children:
            appropriate = (len(scopes) == len(set(scopes)) and self.collected == self.children.keys()
                           and all(len(ms) == 1 for ms in self.children.values()))
        complete = bool(answer) and self.score(answer) and (self.scenario != 'delegated' or appropriate)
        return dict(scenario=self.scenario, complete=complete,
                    rounds=rounds, tokens=tokens, tools=self.calls, repeats=self.repeats,
                    todo=self.todos > 0, todo_first=self.todo_first, todo_updates=self.todos,
                    todo_closed=all(r['status'] == 'completed' for r in self.latest_todos) if self.todos else None,
                    edit_file=self.edits.count('edit_file'), changes=len(self.edits),
                    verified=self.checked, passed=self.check, parallel_batches=self.batches,
                    children=len(self.children), unsupported_commands=self.unsupported_commands,
                    appropriate_delegation=appropriate)


def evaluate(scenario, system, tools, request, max_rounds=8):
    fixture = Fixture(scenario)
    messages = [dict(role='system', content=system), dict(role='user', content=SCENARIOS[scenario])]
    tokens = 0
    answer = ''
    stop = 'round_limit'
    for turn in range(1, max_rounds + 1):
        response = request(dict(model=MODEL, messages=messages, tools=tools, stream=False, max_tokens=1800))
        tokens += response['usage']['total_tokens']
        choice = response['choices'][0]
        msg = choice['message']
        if choice.get('finish_reason') == 'length':
            stop = 'output_limit'
            break
        calls = msg.get('tool_calls') or []
        if not calls:
            stop = 'answer'
            answer = msg.get('content') or ''
            break
        if len(calls) > 16:
            stop = 'call_limit'
            break
        messages.append(msg)
        for call in calls:
            fn = call['function']
            result = fixture.call(fn['name'], fn['arguments'])
            messages.append(dict(role='tool', tool_call_id=call['id'], content=result))
    return dict(fixture.report(answer, tokens, turn), stop=stop, max_rounds=max_rounds)


def aggregate(rows):
    def ratio(n, d):
        return round(n / d, 4) if d else None

    def rate(key, selected):
        return ratio(sum(r[key] for r in selected), len(selected))

    changes = [r for r in rows if r['changes']]
    complex_tasks = [r for r in rows if r['scenario'] == 'feature']
    return dict(complex_todo_rate=rate('todo', complex_tasks),
                complex_todo_first_rate=rate('todo_first', complex_tasks),
                local_edit_rate=ratio(sum(r['edit_file'] for r in rows), sum(r['changes'] for r in rows)),
                verification_rate=rate('verified', changes),
                repeated_call_rate=ratio(sum(r['repeats'] for r in rows), sum(r['tools'] for r in rows)),
                appropriate_delegation_rate=rate('appropriate_delegation', rows),
                completion_rate=rate('complete', rows),
                tokens_per_task=ratio(sum(r['tokens'] for r in rows), len(rows)))


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


def live_request():
    key = os.environ.get('DEEPSEEK_API_KEY')
    if not key:
        cfg = json.loads((Path.home() / '.thin/config.json').read_text())
        provider = cfg['llm']['providers']['deepseek']
        if provider['base_url'].rstrip('/') != 'https://api.deepseek.com':
            raise ValueError('Set DEEPSEEK_API_KEY for the official endpoint')
        key = provider['api_key']
    opener = urllib.request.build_opener(NoRedirect)

    def request(body):
        req = urllib.request.Request(ENDPOINT, data=json.dumps(body, ensure_ascii=False).encode(),
                                     headers={'Authorization': 'Bearer ' + key, 'Content-Type': 'application/json'})
        with opener.open(req, timeout=60) as response:
            return json.load(response)
    return request


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('app', type=Path)
    parser.add_argument('--live', action='store_true', help='Send paid requests to the official DeepSeek API')
    parser.add_argument('--scenario', action='append', choices=SCENARIOS)
    parser.add_argument('--max-rounds', type=int, choices=range(1, 17), default=8)
    options = parser.parse_args()
    system, tools = contract(options.app)
    if not options.live:
        print('Offline contract captured. No remote requests sent.')
        return
    request = live_request()
    rows = []
    for scenario in options.scenario or SCENARIOS:
        rows.append(evaluate(scenario, system, tools, request, options.max_rounds))
    print(json.dumps(dict(model=MODEL, fixture_version=1, runs=rows, metrics=aggregate(rows)), indent=2))
    if not all(row['complete'] for row in rows):
        raise SystemExit(1)


if __name__ == '__main__':
    main()
