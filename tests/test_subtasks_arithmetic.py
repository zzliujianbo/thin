"""Offline request-boundary tests for the opt-in arithmetic probe. No user config."""
from copy import deepcopy
from http.server import ThreadingHTTPServer
import json
from pathlib import Path
import sys
import threading
import unittest
from urllib.error import HTTPError
from urllib.request import build_opener, ProxyHandler, Request

sys.path.insert(0, str(Path(__file__).resolve().parent / 'product'))
import subtasks_arithmetic as a


def msg(role, content, **fields):
    return dict(role=role, content=content, **fields)


def request(role='root'):
    sub = role != 'root'
    return dict(model=a.MODEL, stream=True, tools=[{'function': {'name': 'read_file' if sub else 'subagent'}}],
                messages=[msg('system', 'fixture'), msg('user', 'Delegated task:\n' + a.TASKS[role] if sub else a.ROOT)])


def action(id_, name, args):
    return dict(id=id_, function=dict(name=name, arguments=json.dumps(args)))


def result(id_, value):
    return msg('tool', json.dumps(value), tool_call_id=id_)


def report(n, name):
    return dict(id=n, status='completed', report=a.ANSWERS[name], side_effects=[])


def history():
    body = request()
    body['messages'] += [msg('assistant', '', tool_calls=[action(k, 'subagent', dict(name=k, task=v)) for k,v in a.TASKS.items()]),
                         result('alpha', {'id': 41}), result('beta', {'id': 17}),
                         msg('assistant', '', tool_calls=[action('collect', 'get_subagent_result', {'id':'17'})]),
                         result('collect', report(17, 'beta')),
                         msg('user', a.ENVELOPE + json.dumps([report(41, 'alpha')]))]
    return body


class ProbeTests(unittest.TestCase):
    def test_real_endpoint_locally_answers_suggestion_after_five_but_refuses_sixth_inference(self):
        p = a.Probe()
        forwarded = []
        def forward(raw):
            forwarded.append(raw)
            raise AssertionError('must not forward after five')
        srv = ThreadingHTTPServer(('127.0.0.1', 0), a.handler_for(p, forward, 'test-ticket'))
        self.addCleanup(srv.server_close)
        t = threading.Thread(target=srv.serve_forever, daemon=True)
        t.start()
        self.addCleanup(t.join)
        self.addCleanup(srv.shutdown)
        opener = build_opener(ProxyHandler({}))
        def post(body, ticket='test-ticket'):
            with opener.open(Request('http://127.0.0.1:%d/v1/chat/completions' % srv.server_port,
                                     headers={'Authorization': 'Bearer ' + ticket}, data=json.dumps(body).encode()), timeout=3) as resp:
                return resp.read()
        with self.assertRaises(HTTPError) as stranger:
            post(request(), 'unrelated-ticket')
        self.assertEqual(stranger.exception.code, 403)
        stranger.exception.close()
        self.assertIsNone(p.error)
        self.assertFalse(p.calls)
        self.assertFalse(forwarded)
        handler = type('Handler', (), {'path': '/v1/chat/completions'})()
        for role in ('root','alpha','beta','root','root'):
            self.assertEqual(role, p.admit(handler, request(role)))
        p.history(history())
        p.suggestions.complete(history())
        sg = dict(model=a.MODEL, stream=True, messages=[msg('system','Suggest a next user message for Thin.'),
                  msg('user',json.dumps({'question':a.ROOT, 'answer':a.FINAL, 'history':[]}))])
        frame, done = post(sg).strip().split(b'\n\n')
        self.assertEqual(done, b'data: [DONE]')
        self.assertTrue(frame.startswith(b'data: '))
        content = json.loads(frame[6:])['choices'][0]['delta']['content']
        self.assertEqual(json.loads(content), {'suggestion': None})
        self.assertIsNone(p.error)
        self.assertEqual(p.suggestions.count,1)
        with self.assertRaises(HTTPError) as caught:
            post(history())
        self.assertEqual(caught.exception.code,403)
        caught.exception.close()
        self.assertEqual(p.error,'sixth_inference:root')
        self.assertEqual(p.calls,{'root':3,'alpha':1,'beta':1})
        self.assertEqual(p.reports,{'alpha':'41','beta':'17'})
        self.assertEqual(forwarded,[])

    def test_user_substrings_are_not_dispatch_and_sixth_child_is_identified(self):
        p = a.Probe()
        handler = type('Handler', (), {'path': '/v1/chat/completions'})()
        body = request('alpha')
        body['messages'][1]['content'] += ' Suggest a next user message for Thin.'
        with self.assertRaisesRegex(a.Check,'unknown_request'):
            p.admit(handler,body)
        self.assertFalse(p.calls)
        p.calls.update(root=3,alpha=1,beta=1)
        with self.assertRaisesRegex(a.Check,'sixth_inference:alpha'):
            p.admit(handler,request('alpha'))

    def test_missing_usage_is_not_reported_as_a_complete_total(self):
        p = a.Probe()
        p.calls.update(root=1, alpha=1)
        p.usage.append((10, 3))
        self.assertEqual(p.evidence()['tokens'], {'input': None, 'output': None})
        p.usage.append((8, None))
        self.assertEqual(p.evidence()['tokens'], {'input': 18, 'output': None})

    def test_reports_are_bound_to_launch_and_collection_ids_and_counted_once(self):
        p = a.Probe()
        body = history()
        p.history(body)
        p.history(body)  # replay of exactly the same history is not another report
        self.assertEqual(p.reports,{'alpha':'41','beta':'17'})
        for label, mutate in [('collect_identity', lambda b: b['messages'].__setitem__(-2,result('collect',report(41,'alpha')))),
                              ('wrong_report', lambda b: b['messages'].__setitem__(-1,msg('user',a.ENVELOPE+json.dumps([report(41,'beta')])))),
                              ('unknown_or_duplicate_report', lambda b: b['messages'].append(b['messages'][-1]))]:
            with self.subTest(label=label):
                altered = deepcopy(body)
                mutate(altered)
                with self.assertRaisesRegex(a.Check,label):
                    a.Probe().history(altered)

if __name__ == '__main__':
    unittest.main()
