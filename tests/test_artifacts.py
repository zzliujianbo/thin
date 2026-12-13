import contextlib
import io
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import run as runner
from tools import artifacts
from tools import build_cache as cache


class ArtifactsTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.logs = self.root / '.zig-cache' / 'workflow'
        self.logs.mkdir(parents=True)
        stack = contextlib.ExitStack()
        self.addCleanup(stack.close)
        stack.enter_context(patch.object(cache, 'idle', return_value=True))
        stack.enter_context(contextlib.redirect_stdout(io.StringIO()))
        stack.enter_context(patch.dict(os.environ, {}, clear=True))

    def record(self, i):
        p = self.logs / f'fast-{i:08d}'
        p.mkdir()
        (p / 'stage.log').write_text('ok')
        (p / 'summary.json').write_text(json.dumps(dict(
            stage='fast', stages=[], status='passed', log=str((p / 'stage.log').relative_to(self.root)))))
        os.utime(p, (i, i))
        return p

    def test_newest_ten_only_complete_owned_runs_and_keep_unrelated_paths(self):
        runs = [self.record(i) for i in range(12)]
        incomplete = self.record(20)
        (incomplete / 'summary.json').unlink()
        custom = self.record(21)
        (custom / 'other').touch()
        redirect = self.record(22)
        (redirect / 'stage.log').unlink()
        (redirect / 'stage.log').symlink_to(custom / 'other')
        (self.logs / 'fast-12345678').symlink_to(incomplete)
        artifacts.prune(self.root, dry_run=True)
        self.assertTrue(all(p.exists() for p in runs))
        artifacts.prune(self.root)
        self.assertEqual([p for p in runs if p.exists()], runs[-10:])
        artifacts.prune(self.root, clear=True)
        self.assertEqual(set(self.logs.iterdir()), {incomplete, custom, redirect, self.logs / 'fast-12345678'})

    def test_budget_open_files_and_mount_protection(self):
        old, new = self.record(1), self.record(2)
        with patch.object(artifacts, 'REPORT_LIMIT', 1):
            with patch.object(cache, 'mounted', return_value=True):
                artifacts.prune(self.root)
            self.assertTrue(old.exists())
            with patch.object(cache, 'idle', return_value=False):
                artifacts.prune(self.root)
            self.assertTrue(old.exists())
            artifacts.prune(self.root)
            self.assertFalse(old.exists())
            self.assertTrue(new.exists())

    def test_subscription_removes_success_and_keeps_three_failures(self):
        with artifacts.subscription_workspace(self.root) as folder:
            (folder / 'log').touch()
        self.assertFalse(folder.exists())
        failures = self.root / '.zig-cache' / 'test-failures'
        self.assertFalse(failures.exists())
        for i in range(4):
            with self.assertRaisesRegex(AssertionError, 'fixture failure'):
                with artifacts.subscription_workspace(self.root) as folder:
                    (folder / 'log').write_text(str(i))
                    raise AssertionError('fixture failure')
            self.assertFalse(folder.exists())
            for slot in failures.iterdir():
                os.utime(slot, (int((slot / 'workspace/log').read_text()),) * 2)
        self.assertEqual(sorted((p / 'workspace/log').read_text() for p in failures.iterdir()), ['1', '2', '3'])

    def test_commands_do_not_start_build_or_create_logs(self):
        with patch.object(runner, 'ROOT', self.root), patch.object(runner, 'run') as run:
            for args in (['cache-status'], ['clean', '--dry-run'], ['clean-all']):
                self.assertEqual(0, runner.main(args))
            run.assert_not_called()
        self.assertEqual([], list(self.logs.iterdir()))
        with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
            runner.parse_args(['full', '--dry-run'])

    def test_diagnostic_report_is_private_to_one_run_and_required(self):
        (self.root / 'build.zig').touch()
        def execute(cmd, **kwargs):
            self.assertEqual(['--cache-dir', 'fixture', '--'], cmd[-4:-1])
            report = Path(cmd[-1])
            self.assertEqual(self.logs, report.parent.parent)
            self.assertEqual('report.json', report.name)
            if publish:
                report.write_text('{}')
            return type('Result', (), dict(returncode=0, stdout=''))

        with patch.object(runner, 'normalized_command', side_effect=lambda cmd: cmd):
            for publish in (False, True):
                status = runner.run(['diagnose-stream'], self.root, execute, cache_dir='fixture')
                self.assertEqual(0 if publish else 1, status)
