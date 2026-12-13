"""Retention of completed local test logs, stream profiles and failure fixtures."""
from contextlib import contextmanager
import json
import os
from pathlib import Path
import re
import shutil
import tempfile

from . import build_cache as cache

KEEP_RUNS = 10
KEEP_FAILURES = 3
REPORT_LIMIT = 200 << 20
FAILURE_MARK = '.thin-subscription-failure-v1'


def completed(p):
    """Identify a finished run by its self-referencing summary, including old logs."""
    if not cache.private_dir(p):
        return False
    if p.parent.name == 'test-failures':
        mark = p / FAILURE_MARK
        return (re.fullmatch(r'subscription-[a-z0-9_]{8}', p.name) and
                mark.is_file() and not mark.is_symlink() and
                {q.name for q in p.iterdir()} == {FAILURE_MARK, 'workspace'} and
                cache.private_dir(p / 'workspace'))
    if not re.fullmatch(r'[a-z][a-z0-9-]*-[a-z0-9_]{8}', p.name):
        return False
    files = {q.name for q in p.iterdir() if q.is_file() and not q.is_symlink()}
    expected = {'stage.log', 'summary.json'}
    if p.name.startswith('diagnose-stream-') and 'report.json' in files:
        expected.add('report.json')
    if files != expected or any(q.name not in expected for q in p.iterdir()):
        return False
    summary = p / 'summary.json'
    if summary.stat().st_size > 1 << 20:
        return False
    try:
        meta = json.loads(summary.read_bytes())
    except ValueError:
        return False
    return (isinstance(meta, dict) and meta.get('stage') == p.name.rsplit('-', 1)[0]
            and meta.get('log') == f'.zig-cache/workflow/{p.name}/stage.log'
            and bool(meta.get('status')) and isinstance(meta.get('stages'), list))


def expired(parent, keep, limit, clear=False):
    runs = sorted((p for p in parent.iterdir() if completed(p)),
                  key=lambda p: (p.stat().st_mtime_ns, p.name), reverse=True)
    total = 0
    for i, p in enumerate(runs):
        if clear or i >= keep:
            yield p
        elif limit is not None:
            total += sum(q.stat().st_blocks * 512 for q in p.iterdir())
            # The latest report remains available even if it alone is oversized.
            if i and total > limit:
                yield p


def prune(root, *, clear=False, dry_run=False):
    base = root / '.zig-cache'
    if not cache.private_dir(base):
        return
    # Lock the parent so inspecting open files under a child excludes our lock.
    fd = os.open(base, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        if not cache.exclusive(fd):
            return
        for name, keep, limit in [('workflow', KEEP_RUNS, REPORT_LIMIT),
                                  ('test-failures', KEEP_FAILURES, None)]:
            parent = base / name
            if not cache.private_dir(parent) or cache.mounted(parent):
                continue
            old = list(expired(parent, keep, limit, clear))
            if not old:
                continue
            if not cache.idle(parent, builds=False):
                print(f'cache: retained {name} (in use)')
                continue
            count = 0
            for p in old:
                if completed(p) and not cache.mounted(p):
                    if not dry_run:
                        shutil.rmtree(p)
                    count += 1
            verb = 'would remove' if dry_run else 'removed'
            print(f'cache: {verb} {count} completed {name} entries', flush=True)
    finally:
        os.close(fd)


def maintain(root):
    try:
        prune(root)
    except cache.ERRORS as exc:
        cache.cleanup_error(exc)


@contextmanager
def subscription_workspace(root):
    # Keep the IPC socket paths short, including in deeply nested checkouts.
    tmp = Path(tempfile.mkdtemp(prefix='thin-subscribe.', dir='/tmp')).resolve()
    try:
        yield tmp
    except BaseException:
        # Move the fixture after teardown. If that fails, retain the original
        # evidence and never mask the test failure with a cleanup error.
        slot = tmp
        try:
            parent = root / '.zig-cache' / 'test-failures'
            if parent.resolve() != parent or not cache.private_dir(tmp) or cache.mounted(tmp):
                raise RuntimeError('redirected evidence path')
            parent.mkdir(parents=True, mode=0o700, exist_ok=True)
            if not cache.private_dir(parent):
                raise RuntimeError('unowned evidence directory')
            slot = Path(tempfile.mkdtemp(prefix='subscription-', dir=parent))
            shutil.move(tmp, slot / 'workspace')
            (slot / FAILURE_MARK).touch(mode=0o600)
            print('EVIDENCE=' + str(slot), flush=True)
            maintain(root)
        except cache.ERRORS as exc:
            cache.cleanup_error(exc)
            print('EVIDENCE=' + str(tmp if tmp.exists() else slot), flush=True)
        raise
    else:
        if not cache.private_dir(tmp) or cache.mounted(tmp):
            raise RuntimeError('subscription workspace changed during test')
        shutil.rmtree(tmp)


def status(root):
    base = root / '.zig-cache'
    print(f'cache: free {shutil.disk_usage(root).free / 2**30:.2f} GiB, '
          f'build thresholds {cache.HIGH >> 30}/{cache.LOW >> 30} GiB, '
          f'keep {KEEP_RUNS} runs ({REPORT_LIMIT >> 20} MiB), {KEEP_FAILURES} failures')
    for name in ('test-builds', 'workflow', 'test-failures', 'o', 'optimization'):
        path = base / name
        if path.resolve() != path:
            print(f'cache: {name} redirected, ignored')
            continue
        size = cache.allocated(path) if path.is_dir() else 0
        info = 'unmanaged' if name in ('o', 'optimization') else 'managed'
        print(f'cache: {name} {size / 2**20:.1f} MiB ({info})')
