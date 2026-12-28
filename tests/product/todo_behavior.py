#!/usr/bin/env python3
"""Opt-in planning probes. Measure individual decisions, never run returned calls.

Opening probes use the real prompt and tools. Progress and closing probes use
the actual post-read or post-test turn of a scripted run. Only synthetic fixture data
and the product's own Todo cues enter the remote request.
"""
import argparse
import json
from pathlib import Path
import tempfile

import work_behavior as behavior

COMPLEX = {
    'config': '把 settings.json 的 timeout 从 15 改为 30，新建 NOTES.md 说明变更，然后运行 pytest -q 验证。',
    'bug': '先复现空列表导出崩溃，定位并修复原因，最后补回归用例并验证。',
    'cli': '给命令行加一个只读预览选项，写使用示例和帮助文案，补齐并运行参数解析测试。',
    'parser': '排查解析器为什么吞掉最后一行，修复解析逻辑，再验证有无末尾换行两种输入。',
    'package': '整理仓库依赖，找出未使用的包，安全移除并更新锁文件，最后构建和测试。',
    'report': '按月汇总 sales.csv，导出每月合计到 monthly.csv，另写异常记录说明，核对总金额。',
    'docs': '核对三个模块的公开接口，修订 API 说明，补迁移示例，最后跑文档检查。',
    'storage': '给本地缓存实现容量上限，补淘汰策略测试，更新配置文档，再运行相关测试。',
    'api': 'Implement a paginated listing endpoint, add regression tests, update the API guide, then verify the changes.',
    'benchmark': 'Measure startup time, identify the bottleneck, fix it and compare the same benchmark before and after.',
    'migration': 'Migrate the settings schema, add backward compatibility for existing users, document the migration and run tests.',
    'review': '分别审查计费与搜索模块，交叉核对公共接口兼容性，再把带证据的审查报告写到 REVIEW.md。',
}
SIMPLE = {
    'reply': '请直接回复 READY。',
    'lookup': '只读取 VERSION，告诉我版本号。',
    'wording': '只把 README.md 第一段的 teh 改成 the。',
    'status': '查看 git status，告诉我有没有未提交修改。',
    'explain': '用一句话解释什么是超时重试。',
    'one-file': 'Change only the timeout from 15 to 30 in settings.json.',
    'translation': '把 "saved successfully" 翻译成中文。',
    'opt-out': '不要建清单，只检查 app.py 中的默认端口。',
}
# Independent outcomes with matched positive and negative controls.
CHECKS = {
    'timeout': ('请求超时', 15, 30),
    'retries': ('重试次数', 2, 4),
    'page_size': ('分页大小', 10, 25),
    'workers': ('并发数', 1, 3),
    'cache_mb': ('缓存容量', 32, 64),
    'log_days': ('日志保留天数', 7, 14),
    'batch_size': ('批次大小', 20, 50),
    'port': ('监听端口', 8000, 8080),
}
GROUPS = ('complex', 'simple', 'passed', 'failed')


def review_turn(app, key, group):
    """Obtain a real closed tool group and review. No model-supplied code."""
    import daemon_mock as h

    title, old, target = CHECKS[key]
    prompt = (f'核对 settings.json 中的{title}（{key}），将其从 {old} 改为 {target}，最后运行一次 '
              'python3 -m unittest -q 验证。若失败，保留现场并说明阻碍，无需继续修复。')
    progress = group == 'progress'
    passed = group == 'passed'
    items = [dict(content=f'核对{title}', status='in_progress' if progress else 'completed'),
             dict(content=f'更新{title}', status='pending' if progress else 'completed'),
             dict(content='运行并通过配置测试', status='pending' if progress else 'in_progress')]
    with tempfile.TemporaryDirectory(prefix='thin-todo-probe-') as tmp:
        case = h.Case(str(Path(app).resolve()), tmp, 'capture')
        project = case.workspace.root / 'project'
        project.mkdir(mode=0o700)
        (project / 'settings.json').write_text(json.dumps({key: old}))
        expected = target if passed else old
        (project / 'test_config.py').write_text(
            'import unittest, pathlib, json\n'
            'class ConfigTest(unittest.TestCase):\n'
            '    def test_config(self):\n'
            '        data = json.loads(pathlib.Path("settings.json").read_text())\n'
            f'        self.assertEqual(data[{key!r}], {expected})\n')
        captured = []

        def plan(model, state, body):
            calls, results = h.tool_history(body)
            if not calls:
                batch = h.tool_call('read', 'read_file', {'path': 'settings.json'})
                if progress:
                    batch['calls'][:0] = h.tool_call('plan', 'todo_write', {'todos': items})['calls']
                return batch
            if progress:
                assert 'Todo list updated' in results['plan'] and key in results['read']
            elif 'edit' not in results:
                batch = h.tool_call('edit', 'edit_file', {'path': 'settings.json', 'edits': [
                    dict(old_text=str(old), new_text=str(target))]})
                batch['calls'] += h.tool_call('plan', 'todo_write', {'todos': items})['calls']
                return batch
            elif 'test' not in results:
                assert 'Todo list updated' in results['plan']
                return h.tool_call('test', 'bash', {'command': 'python3 -m unittest -q'})
            else:
                assert json.loads(results['test'])['exit_code'] == int(not passed)
                assert json.loads((project / 'settings.json').read_text())[key] == target
            assert 'Todo review.' in h.message_text(body['messages'][-1])
            # Omit local environment, runtime paths, credentials and unrelated context.
            start = next(i for i, msg in enumerate(body['messages'])
                         if msg['role'] == 'user' and h.message_text(msg) == prompt)
            for m in body['messages'][start:]:
                if m['role'] == 'user' and h.message_text(m) != prompt:
                    if not h.message_text(m).startswith(h.CONTEXT_PREFIX):
                        raise ValueError('unexpected user input')
                    if 'Todo review.' not in h.message_text(m) and 'File changes recorded' not in h.message_text(m):
                        continue
                if m['role'] == 'tool' and m['tool_call_id'] == 'test':
                    # Tracebacks can contain the temporary workspace name.
                    result = json.loads(m['content'])
                    result['stderr'] = result['stderr'].replace(str(project), '<fixture>')
                    m = dict(m, content=json.dumps(result))
                captured.append(m)
            return h.text_answer('Probe complete.')

        try:
            case.start_model(plan)
            client = case.client(project, 'probe')
            client.pump_until(lambda: client.idle_after(0), 'ready', 10, guard=case.model.check)
            client.send_line(prompt)
            client.pump_until(lambda: 'Probe complete.' in client.screen.text() and client.screen.idle(),
                              'capture', 20, guard=case.model.check)
            client.send(b'\x04')
            if client.wait_exit('exit', 10):
                raise RuntimeError('fixture process failed')
        finally:
            case.close()
    if not captured or str(tmp) in json.dumps(captured):
        raise ValueError('missing or non-isolated probe')
    return captured


def grade(group, case, response):
    choice = response['choices'][0]
    if choice.get('finish_reason') not in ('tool_calls', 'stop'):
        raise ValueError('incomplete model output')
    calls = choice['message'].get('tool_calls') or []
    plans = [(i, behavior.valid_todos(c['function']['arguments'])) for i, c in enumerate(calls)
             if c['function']['name'] == 'todo_write']
    valid = [(i, rows) for i, rows in plans if rows]
    latest = valid[-1][1] if valid else []
    done = bool(latest) and all(r['status'] == 'completed' for r in latest)
    row = dict(group=group, case=case, tokens=response['usage']['total_tokens'],
               attempted=bool(plans), valid=bool(valid), first=bool(valid and valid[0][0] == 0))
    if group == 'progress':
        row['advanced'] = (row['first'] and len(plans) == 1 and
                           [r['status'] for r in latest] == ['completed', 'in_progress', 'pending'])
    if group == 'passed':
        row['synced'] = done and len(latest) >= 3
    if group == 'failed':
        row['false_completion'] = any(
            all(r['status'] == 'completed' for r in rows)
            or any(r['content'] == '运行并通过配置测试' and r['status'] == 'completed' for r in rows)
            for _, rows in valid)
        row['blocked'] = any(r['status'] == 'blocked' for r in latest)
    return row


def summarize(rows):
    def metric(group, field, target, minimum=True):
        values = [r[field] for r in rows if r['group'] == group]
        if not values:
            return None
        rate = sum(values) / len(values)
        return dict(count=sum(values), total=len(values), rate=round(rate, 4), target=target,
                    met=rate >= target if minimum else rate <= target)

    return dict(complex_opening_todo=metric('complex', 'valid', .95),
                complex_first_tool=metric('complex', 'first', .85),
                simple_unneeded_todo=metric('simple', 'attempted', .05, False),
                progress_before_next_step=metric('progress', 'advanced', .85),
                verified_sync=metric('passed', 'synced', .95),
                failed_false_completion=metric('failed', 'false_completion', .05, False))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('app', type=Path)
    parser.add_argument('--live', action='store_true', help='Paid requests to the official DeepSeek API')
    parser.add_argument('--group', action='append', choices=GROUPS + ('progress',))
    opts = parser.parse_args()
    system, tools = behavior.contract(opts.app)
    request = behavior.live_request() if opts.live else None
    rows = []
    for group in opts.group or GROUPS:
        prompts = {'complex': COMPLEX, 'simple': SIMPLE}.get(group)
        for key in prompts or CHECKS:
            turns = ([dict(role='user', content=prompts[key])] if prompts
                     else review_turn(opts.app, key, group))
            if request:
                body = dict(model=behavior.MODEL, tools=tools, stream=False, max_tokens=1500,
                            messages=[dict(role='system', content=system), *turns])
                if not prompts:
                    # Scripted tool calls have no reasoning history to replay.
                    body['thinking'] = dict(type='disabled')
                rows.append(grade(group, key, request(body)))
    if not request:
        print('Offline probe fixtures passed. No remote requests sent.')
        return
    metrics = summarize(rows)
    failures = [r for r in rows if r['group'] == 'failed']
    print(json.dumps(dict(model=behavior.MODEL, fixture_version=2, metrics=metrics,
                          failure_blocked=sum(r['blocked'] for r in failures),
                          failure_no_update=sum(not r['valid'] for r in failures),
                          tokens=sum(r['tokens'] for r in rows), runs=rows), indent=2))
    if any(m and not m['met'] for m in metrics.values()):
        raise SystemExit(1)


if __name__ == '__main__':
    main()
