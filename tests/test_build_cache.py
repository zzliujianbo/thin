import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from tools import build_cache as cache


class CacheTests(unittest.TestCase):
    def test_mountinfo_protects_paths_with_escaped_spaces_and_backslashes(self):
        entry = br'30 25 8:1 / /tmp/thin\040work/a\134b/o/data rw - ext4 /dev/root rw'
        with patch('os.path.exists', return_value=True), patch.object(Path, 'read_bytes', return_value=entry):
            self.assertTrue(cache.mounted(Path(r'/tmp/thin work/a\b')))
            self.assertFalse(cache.mounted(Path(r'/tmp/thin work/a')))

    def test_watermark_rotation_evicts_oversized_idle_cache_without_another_build(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            base = root / '.zig-cache/test-builds'
            base.mkdir(parents=True)
            g = cache.generation(base, 0)
            for name in ('o', 'h'):
                (g / name).mkdir()
                (g / name / 'fixture').write_bytes(b'x' * 8192)
            size = cache.allocated(g)
            cache.trim(base, g, high=size, low=0)
            self.assertEqual(cache.generations(base), [g])
            cache.trim(base, g, high=size-1, low=0, unused=lambda p: False)
            self.assertTrue(g.exists())
            with patch.object(cache, 'mounted', return_value=True):
                cache.trim(base, g, high=size-1, low=0, unused=lambda p: True)
            self.assertTrue((g / 'h/fixture').exists())
            self.assertTrue((g / 'o/fixture').exists())
            cache.trim(base, g, high=size-1, low=0, unused=lambda p: True)
            self.assertFalse(g.exists())
            self.assertEqual(cache.generations(base), [base / 'g00000001'])
            self.assertTrue(cache.owned(base / 'g00000001'))

    def test_oldest_first_stops_at_low_watermark_and_preserves_warm_cache(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp).resolve()
            old, intermediate, current = [cache.generation(base, i) for i in range(3)]
            with patch.object(cache, 'allocated', return_value=10):
                cache.trim(base, current, high=25, low=20, unused=lambda p: True)
                self.assertEqual(cache.generations(base), [intermediate, current])
                cache.trim(base, current, high=15, low=1, unused=lambda p: True)
                self.assertEqual(cache.generations(base), [current])

    def test_manual_cleanup_dry_run_busy_runner_and_custom_content(self):
        with tempfile.TemporaryDirectory() as tmp, patch.dict(os.environ, {}, clear=True), \
                patch.object(cache, 'idle', return_value=True):
            root = Path(tmp).resolve()
            with cache.managed(root) as current:
                cache.clean_builds(root, 'clean-all', False)
                self.assertTrue(current.exists())
            for action, dry in [('clean', False), ('clean-all', True)]:
                cache.clean_builds(root, action, dry)
                self.assertTrue(current.exists())
            custom = current / 'notes'
            custom.touch()
            cache.clean_builds(root, 'clean-all', False)
            self.assertTrue(custom.exists())
            custom.unlink()
            with patch.dict(os.environ, {'ZIG_LOCAL_CACHE_DIR': str(current)}):
                cache.clean_builds(root, 'clean-all', False)
            self.assertTrue(current.exists())
            cache.clean_builds(root, 'clean-all', False)
            self.assertFalse(current.exists())

    def test_parallel_runner_and_explicit_external_cache_skip_cleanup(self):
        with tempfile.TemporaryDirectory() as tmp, patch.dict(os.environ, {}, clear=True):
            root = Path(tmp).resolve()
            with patch.object(cache, 'trim') as trim:
                with cache.managed(root) as first:
                    with cache.managed(root) as second:
                        self.assertEqual(first, second)
                    trim.assert_not_called()
                trim.assert_called_once()
            with patch.dict(os.environ, {'ZIG_LOCAL_CACHE_DIR': tmp}):
                with cache.managed(root) as selected:
                    self.assertIsNone(selected)

    def test_rotation_before_launch_and_after_exit_without_large_files(self):
        with tempfile.TemporaryDirectory() as tmp, patch.dict(os.environ, {}, clear=True):
            root = Path(tmp).resolve()
            base = root / '.zig-cache/test-builds'
            base.mkdir(parents=True)
            old = cache.generation(base, 0)
            with patch.object(cache, 'allocated', return_value=cache.HIGH + 1), \
                    patch.object(cache, 'idle', return_value=True):
                with cache.managed(root) as selected:
                    self.assertFalse(old.exists())
                    self.assertTrue(cache.owned(selected))
                self.assertFalse(selected.exists())
                self.assertTrue(cache.owned(base / 'g00000002'))

    def test_unmarked_or_linked_cache_not_deleted(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp).resolve()
            g = cache.generation(base, 0)
            fresh = cache.generation(base, 1)
            (g / cache.MARK).unlink()
            cache.trim(base, fresh, high=1, low=0, unused=lambda p: True)
            self.assertTrue(g.exists())
            (base / 'g00000002').symlink_to(g, target_is_directory=True)
            self.assertFalse(cache.owned(base / 'g00000002'))
