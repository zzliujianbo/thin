import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

PRODUCT = Path(__file__).resolve().parent / 'product'
with patch.object(sys, 'path', [str(PRODUCT), *sys.path]):
    from daemon_mock import check_stream_sequence, compare_stream, stream_measurement


class StreamMeasurementTests(unittest.TestCase):
    def test_p95_target_is_advisory_and_missing_samples_fail(self):
        for ms, met in [(30, True), (38.372, False)]:
            report = stream_measurement([1] * 1519 + [ms] * 81, 1600, False)
            self.assertEqual((report['p95_ms'], report['target_met']), (ms, met))
        with self.assertRaises(AssertionError):
            stream_measurement([1], 1600, True)

    def test_wrap_is_not_loss_and_content_errors_still_fail(self):
        check_stream_sequence('K0000 K00\n01 K0002', 3)
        for text in ['K0000 K0002', 'K0001 K0000 K0002', 'K0000 K0001 K0001 K0002',
                     'K0000 K00 01 K0002', 'K0000 K00019 K0002']:
            with self.subTest(text=text), self.assertRaises(AssertionError):
                check_stream_sequence(text, 3)

    def test_optimized_python_cannot_skip_functional_assertions(self):
        result = subprocess.run([sys.executable, '-B', '-O', str(PRODUCT / 'daemon_mock.py'), '--compare-stream', 'old', 'new'],
                                capture_output=True, text=True, timeout=10)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('assertions must be enabled', result.stderr)

    def test_abba_pins_inputs_preserves_each_pair_and_propagates_failure(self):
        with tempfile.TemporaryDirectory() as base:
            paths = [Path(base) / label for label in 'AB']
            for path in paths:
                path.write_text(path.name)
                path.chmod(0o700)
            calls = []
            def measure(exe, root, daemon=False):
                self.assertTrue(root.is_dir() and os.access(exe, os.X_OK))
                calls.append((Path(exe).read_text(), daemon))
                paths[1].write_text('replacement')
                return {'visibility_latency': {'mode': 'daemon' if daemon else 'foreground', 'p95_ms': 40 + len(calls)}}

            with patch('builtins.print') as output, patch('daemon_mock.case_streaming', side_effect=measure):
                compare_stream(paths)
            self.assertEqual(calls, [(label, mode) for mode in (False, True) for label in 'ABBA'])
            records = [json.loads(c.args[0].split(' ', 1)[1]) for c in output.call_args_list if c.args[0].startswith('STREAM_COMPARE ')]
            self.assertEqual([(r['mode'], r['p95_ms'], r['paired_B_minus_A_ms']) for r in records],
                             [('foreground', [41,42,43,44], [1,-1]), ('daemon', [45,46,47,48], [1,-1])])
            with patch('builtins.print'), patch('daemon_mock.case_streaming', side_effect=AssertionError('lost marker')) as run:
                with self.assertRaisesRegex(AssertionError, 'lost marker'):
                    compare_stream(paths)
                self.assertEqual(run.call_count, 1)
