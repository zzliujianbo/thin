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
    from daemon_mock import Screen, check_stream_sequence, compare_stream, stream_measurement, stream_row_marker
    from stream_diagnostics import STAGES, TICKS_PER_SECOND, analyze, process_counters, summarize, window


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

    def test_screen_ascii_runs_match_split_reads_and_pending_wrap(self):
        screen = Screen(5, rows=2)
        screen.feed(b'K0000\x1b[0m')
        self.assertTrue(screen.wrap_pending)
        screen.feed(b'K0001')
        self.assertEqual([stream_row_marker(row) for row in screen.visible_rows()], [0, 1])
        self.assertEqual(stream_row_marker('K00\n02'), -1)
        data = 'abcde\x1b[32m✓123456789\rABC\b!\nxyz\x1b[2D..\x1b[K'.encode()
        for columns in [1, 5, 12]:
            batch, split = Screen(columns, 2), Screen(columns, 2)
            batch.feed(data)
            for b in data:
                split.feed(bytes([b]))
            self.assertEqual(vars(batch), vars(split))

    def test_process_cpu_and_main_thread_slices_have_independent_units(self):
        stat = '12 (worker ) name) R ' + '0 ' * 10 + '40 10 0'
        with patch.object(Path, 'read_text', side_effect=[stat, '1 22 8']):
            self.assertEqual(process_counters(12), (50, 1, 22, 8))
        w = window(dict(at=0, worker_ticks=50, worker_slices=8, worker_runtime=10),
                   dict(at=50_000_000, worker_ticks=52, worker_slices=11, worker_runtime=1_230_010, available_kib=100), 0)
        self.assertEqual(w['worker_cpu_ms'], 2000 / TICKS_PER_SECOND)
        self.assertEqual(w['worker_main_ms'], 1.23)
        self.assertEqual(w['worker_slices'], 3)
        self.assertIsNone(w['frontend_cpu_ms'])

    def test_probe_timeline_counts_all_coalesced_markers_and_rejects_bad_data(self):
        # Both chunks share one paint and observation.
        times = {name: [1_000_000 * (n + 2)] * 2 for n, name in enumerate(STAGES)}
        times['sent'][0] = 1_000_000
        spans, rows = analyze(times, 2)
        self.assertEqual([row[0] for row in rows], [0, 1_000_000])
        self.assertEqual(spans['sent_to_observed']['p95'], len(STAGES))
        self.assertEqual(spans['sent_to_parsed']['max'], 2)
        for bad in ([], [0, 1], [1, 1]):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                analyze(dict(times, received=bad), 2)
        # Per-chunk durations alone cannot catch an out-of-order timeline.
        with self.assertRaises(ValueError):
            analyze(dict(times, sent=list(reversed(times['sent']))), 2)
        with self.assertRaises(ValueError):
            analyze({}, 0)

    def test_probe_rejects_host_intervals_without_measurable_duration(self):
        for stop in (0, 100, 499):
            with self.subTest(stop=stop), self.assertRaises(ValueError):
                window(dict(at=100), dict(at=stop, available_kib=100), 0)

    def test_probe_unavailable_or_reset_counters_do_not_mean_zero(self):
        left = dict(at=0, ticks=10, idle=5, iowait=1, cpu=500, io=100, available_kib=100)
        right = dict(at=50_000_000, ticks=20, idle=7, iowait=2, cpu=1500, io=80,
                     worker=5000, available_kib=90)
        w = window(left, right, 0)
        self.assertEqual(w['cpu_busy_pct'], 70)
        self.assertEqual(w['cpu_pressure_ms'], 1)
        for key in ('worker_wait_ms', 'memory_pressure_ms', 'io_pressure_ms'):
            self.assertIsNone(w[key])
        row = [i * 1_000_000 for i in range(len(STAGES))]
        result = summarize([row], [w], 30)
        self.assertEqual(result['host']['cpu_pressure_pct'], 2)
        self.assertIsNone(result['host']['worker_wait_pct'])
        self.assertEqual(result['during_slow']['windows'], 0)
        self.assertIsNone(result['during_slow']['available_min_kib'])

    def test_probe_slow_windows_count_once_and_keep_a_strict_latency_threshold(self):
        w = window(dict(at=0), dict(at=50_000_000, available_kib=20), 0)
        w.update(observer_wait_ms=20, cpu_busy_pct=80)
        next_window = dict(w, start_ms=50, duration_ms=100, observer_wait_ms=10, cpu_busy_pct=20)
        early = [0] * (len(STAGES) - 2) + [40_000_000, 41_000_000]
        threshold = [50_000_000] * (len(STAGES) - 1) + [80_000_000]
        report = summarize([early, early, threshold], [w, next_window], 30)
        self.assertEqual(report['over_target'], 2)
        self.assertEqual(report['slow_intervals'], 1)
        self.assertEqual(report['longest_stage_over_target'], {'write_to_batch_read': 2})
        self.assertEqual(report['during_slow']['windows'], 1)
        self.assertEqual(report['during_slow']['observer_wait_pct'], 40)
        self.assertEqual(report['outside_slow']['observer_wait_pct'], 10)
        self.assertEqual(report['host']['cpu_busy_pct'], 40)

    def test_slowest_stage_excludes_adjacent_windows_and_preserves_missing_counters(self):
        w = window(dict(at=0), dict(at=50_000_000, available_kib=100), 0)
        windows = [dict(w, start_ms=i * 50, worker_main_ms=i, worker_slices=i) for i in range(4)]
        first = [0] * (len(STAGES) - 1) + [32_000_000]
        last = [40_000_000, 50_000_000] + [150_000_000] * (len(STAGES) - 2)
        report = summarize([first, last], windows, 30)
        self.assertEqual(report['slow_intervals'], 2)
        slow = report['slowest']
        self.assertEqual((slow['index'], slow['latency_ms']), (1, 110))
        self.assertEqual((slow['stage'], slow['stage_ms']), ('parsed_to_owner', 100))
        self.assertEqual(slow['host_windows'], [1, 2])
        self.assertEqual(slow['host']['worker_main_ms'], 3)
        self.assertIsNone(slow['host']['observer_main_ms'])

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
