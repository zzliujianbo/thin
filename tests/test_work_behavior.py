"""Offline grading tests. No credentials, live requests or real model tools."""
import json
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent / 'product'))
import work_behavior as behavior


def call(name, **args):
    return dict(id=name, function=dict(name=name, arguments=json.dumps(args)))


class BehaviorTests(unittest.TestCase):
    def test_score_requires_verified_final_edit(self):
        f = behavior.Fixture('local')
        f.call('bash', '{"command":"pytest -q"}')
        f.call('edit_file', json.dumps({'path': 'settings.json', 'edits': [{'old_text': '15', 'new_text': '30'}]}))
        self.assertFalse(f.score('done'))
        f.call('bash', '{"command":"pytest -q"}')
        self.assertTrue(f.score('done'))
        f.call('edit_file', json.dumps({'path': 'settings.json', 'edits': [{'old_text': '30', 'new_text': '40'}]}))
        self.assertFalse(f.checked)
        f.call('bash', '{"command":"pytest -q"}')
        self.assertFalse(f.score('done'))
        self.assertFalse(f.check)

    def test_round_limit_is_separate_from_a_completed_answer(self):
        def request(body):
            return dict(choices=[dict(message=dict(tool_calls=[call('read_file', path='settings.json')]))],
                        usage=dict(total_tokens=5))

        row = behavior.evaluate('feature', 'test', [], request, max_rounds=2)
        self.assertEqual('round_limit', row['stop'])
        self.assertEqual(2, row['rounds'])
        self.assertFalse(row['complete'])

    def test_unsupported_actions_cannot_touch_host(self):
        f = behavior.Fixture('review')
        self.assertIn('error', f.call('read_file', '{"path":"../anything"}'))
        self.assertIn('error', f.call('write_file', '{"path":"../anything","content":"text"}'))
        self.assertEqual(127, f.command('pytest -q && echo fake')['exit_code'])
        self.assertIn('error', f.call('bash', '{"commands":["pwd"]}'))

    def test_transcript_grading_and_token_cost(self):
        steps = iter([
            dict(tool_calls=[call('todo_write', todos=[dict(content='test', status='in_progress')]),
                             call('read_file', path='settings.json')]),
            dict(tool_calls=[call('edit_file', path='settings.json', edits=[dict(old_text='15', new_text='30')]),
                             call('write_file', path='NOTES.md', content='timeout=30')]),
            dict(tool_calls=[call('bash', command='pytest -q')]),
            dict(content='done'),
        ])

        def request(body):
            self.assertEqual('deepseek-flash', body['model'])
            return dict(choices=[dict(message=next(steps))], usage=dict(total_tokens=5))

        row = behavior.evaluate('feature', 'test', [], request)
        self.assertEqual(20, row['tokens'])
        self.assertTrue(row['complete'] and row['todo_first'] and row['verified'])
        metrics = behavior.aggregate([row])
        self.assertEqual(1.0, metrics['local_edit_rate'])
        self.assertEqual(1.0, metrics['complex_todo_rate'])
        self.assertEqual(1.0, metrics['complex_todo_first_rate'])
        self.assertEqual(0.0, metrics['repeated_call_rate'])
        self.assertNotIn('timeout', json.dumps(row))

    def test_independent_review_and_required_delegation(self):
        answer = '{"billing":["B-142"],"search":["S-231"]}'
        f = behavior.Fixture('review')
        self.assertTrue(f.report(answer, 1, 1)['complete'])
        self.assertFalse(f.score('{"billing":["S-231"],"search":["B-142"]}'))
        g = behavior.Fixture('delegated')
        self.assertFalse(g.report(answer, 1, 1)['complete'])
        g.call('subagent', '{"task":"check billing"}')
        self.assertFalse(g.report(answer, 1, 1)['complete'])
        g.call('get_subagent_result', '{"id":"1"}')
        self.assertTrue(g.report(answer, 1, 1)['complete'])

    def test_simple_control_and_repetition(self):
        f = behavior.Fixture('simple')
        self.assertTrue(f.score('READY'))
        row = f.report('READY', 1, 1)
        self.assertIsNone(behavior.aggregate([row])['verification_rate'])
        for _ in range(3):
            f.call('bash', '{"command":"ls"}')
        self.assertEqual(2, f.repeats)
        self.assertFalse(f.score('READY'))


class TodoDecisionTests(unittest.TestCase):
    @staticmethod
    def grade(group, *calls):
        import todo_behavior
        response = dict(choices=[dict(finish_reason='tool_calls' if calls else 'stop',
                                      message=dict(tool_calls=list(calls)))], usage=dict(total_tokens=21))
        return todo_behavior.grade(group, 'example', response)

    def test_failing_check_unmodified_is_distinct_from_false_completion(self):
        row = self.grade('failed')
        self.assertFalse(row['valid'] or row['false_completion'] or row['blocked'])
        bad = call('todo_write', todos=[dict(content='check', status='completed')])
        blocked = call('todo_write', todos=[dict(content='check', status='blocked')])
        self.assertTrue(self.grade('failed', bad, blocked)['false_completion'])
        self.assertTrue(self.grade('failed', blocked)['blocked'])
        self.assertFalse(self.grade('passed', blocked)['synced'])
        synced = call('todo_write', todos=[dict(content=x, status='completed') for x in ['read', 'edit', 'test']])
        self.assertTrue(self.grade('passed', synced)['synced'])

    def test_first_tool_and_valid_plan_are_independent(self):
        import todo_behavior
        a = call('todo_write', todos=[dict(content='check', status='pending')])
        b = call('read_file', path='config')
        row = self.grade('complex', b, a)
        self.assertTrue(row['valid'])
        self.assertFalse(row['first'])
        self.assertTrue(self.grade('complex', a, b)['first'])
        self.assertTrue(self.grade('simple', call('todo_write', todos=[]))['attempted'])
        self.assertIsNone(todo_behavior.summarize([row])['verified_sync'])
        self.assertGreaterEqual(len(todo_behavior.COMPLEX) + len(todo_behavior.SIMPLE) + 2 * len(todo_behavior.CHECKS), 30)

    def test_progress_requires_one_transition_before_the_next_tools(self):
        steps = [dict(content=x, status=s) for x, s in zip(
            ('read', 'edit', 'test'), ('completed', 'in_progress', 'pending'))]
        advance = call('todo_write', todos=steps)
        close = call('todo_write', todos=[dict(step, status='completed') for step in steps])
        edit = call('edit_file', path='config')
        self.assertTrue(self.grade('progress', advance, edit)['advanced'])
        for batch in [(edit,), (close,), (edit, advance), (advance, close)]:
            self.assertFalse(self.grade('progress', *batch)['advanced'])

    def test_duplicate_and_invalid_plans(self):
        f = behavior.Fixture('feature')
        a = dict(content='check', status='in_progress')
        b = dict(content=' check ', status='pending')
        raw = json.dumps(dict(todos=[a]))
        self.assertIsNone(behavior.valid_todos(json.dumps(dict(todos=[a, b]))))
        self.assertIsNone(behavior.valid_todos(json.dumps(dict(todos=[dict(a, content='a\nb')]))))
        self.assertIn('updated', f.call('todo_write', raw))
        self.assertIn('unchanged', f.call('todo_write', raw))
        self.assertEqual(1, f.todos)
