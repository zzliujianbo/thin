"""Whole-generation rotation for private Zig caches. Manifests stay with outputs."""
from contextlib import contextmanager
import fcntl
import os
from pathlib import Path
import re
import shutil
import subprocess

HIGH = 4 << 30
LOW = 2 << 30
MARK = '.thin-test-cache-v1'


def generation(base, number):
    p = base / f'g{number:08d}'
    try:
        p.mkdir(mode=0o700)
    except FileExistsError:
        pass
    else:
        (p / MARK).touch(mode=0o600)
    return p


def generations(base):
    return sorted(p for p in base.iterdir() if re.fullmatch(r'g[0-9]{8}', p.name))


def owned(p):
    marker = p / MARK
    return (private_dir(p) and not marker.is_symlink() and marker.is_file() and
            marker.stat().st_uid == os.geteuid() and marker.stat().st_size == 0)


def private_dir(p):
    return p.resolve() == p and p.is_dir() and p.stat().st_uid == os.geteuid() and not (p.stat().st_mode & 0o022)


def allocated(p):
    # Do not cross mount points or dereference symlinks.
    out = subprocess.check_output(['du', '-skx', str(p)], timeout=60)
    return int(out.split()[0]) * 1024


def idle(p, *, builds=True):
    # Unknown command, timeout, permission warning etc. => retain. Other
    # runner builds additionally hold a shared lock for their full lifetime.
    checks = [['lsof', '-nP', '-t', '+D', str(p)]]
    if builds:
        checks.insert(0, ['pgrep', '-x', 'zig'])
    for cmd in checks:
        r = subprocess.run(cmd, capture_output=True, timeout=30)
        if r.returncode != 1 or r.stderr or r.stdout:
            return False
    # A stopped local container may still need its bind source on restart.
    sock = Path('/var/run/docker.sock')
    if sock.exists():
        docker = ['docker', '--host', 'unix:///var/run/docker.sock']
        ids = subprocess.check_output(docker + ['ps', '-aq'], timeout=10).split()
        if ids:
            sources = subprocess.check_output(docker + ['inspect', '--format', '{{range .Mounts}}{{println .Source}}{{end}}', *ids], timeout=15)
            for raw in sources.splitlines():
                if raw:
                    source = Path(os.fsdecode(raw))
                    if p.is_relative_to(source) or source.is_relative_to(p):
                        return False
    return True


def mounted(p):
    if os.path.exists('/proc/self/mountinfo'):
        # ismount() alone misses same-device bind mounts (including single files).
        for line in Path('/proc/self/mountinfo').read_bytes().splitlines():
            name = re.sub(rb'\\([0-7]{3})', lambda m: bytes([int(m[1], 8)]), line.split()[4])
            if Path(os.fsdecode(name)).is_relative_to(p):
                return True
        return False
    return p.is_mount() or any((Path(parent) / d).is_mount() for parent, ds, _ in os.walk(p) for d in ds)


ERRORS = (OSError, ValueError, RuntimeError, subprocess.SubprocessError)
CACHE_FILES = {MARK, 'o', 'h', 'z', 'b', 'c', 'tmp', 'generated-tests'}


def exclusive(fd):
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        return True
    except BlockingIOError:
        return False


def safe_generation(p):
    return owned(p) and not mounted(p) and all(
        q.name in CACHE_FILES and not q.is_symlink() and (q.name == MARK or q.is_dir())
        for q in p.iterdir())


def trim(base, current, *, high=HIGH, low=LOW, unused=None, action='auto', dry_run=False):
    """Called under the exclusive runner lock, before launch or after child exit."""
    dirs = generations(base)
    if not private_dir(base) or not dirs or current != dirs[-1] or not all(owned(p) for p in dirs):
        print('cache: retained unrecognized generation', flush=True)
        return
    sizes = {p: allocated(p) for p in dirs}
    total = sum(sizes.values())
    print(f'cache: builds {total / 2**30:.2f} GiB ({len(dirs)} generation(s))', flush=True)
    if action == 'auto' and total <= high:
        return
    # Keep a warm cache unless it alone exceeds the high watermark. A
    # blocked older generation must never force an otherwise healthy rebuild.
    rotate = sizes[current] > high
    for p in dirs:
        if p == current and not rotate and action != 'clean-all':
            continue
        if action == 'auto' and total <= low:
            break
        if not safe_generation(p) or not (unused or idle)(p) or not safe_generation(p):
            print(f'cache: retained {p.name} (busy or unsafe)', flush=True)
            continue
        if not dry_run:
            if p == current and rotate and action == 'auto':
                generation(base, int(current.name[1:]) + 1)
            shutil.rmtree(p)
        total -= sizes[p]
        verb = 'would retire' if dry_run else 'retired'
        print(f'cache: {verb} {p.name} ({sizes[p] / 2**30:.2f} GiB)', flush=True)
    label = 'projected' if dry_run else 'remaining'
    print(f'cache: builds {label} {total / 2**30:.2f} GiB', flush=True)


def cleanup_error(exc):
    print(f'cache: cleanup skipped ({type(exc).__name__})', flush=True)


@contextmanager
def managed(root):
    base = root / '.zig-cache' / 'test-builds'
    if os.environ.get('ZIG_LOCAL_CACHE_DIR') or base.resolve() != base:
        print('cache: external or redirected cache, automatic rotation disabled', flush=True)
        yield None
        return
    base.mkdir(mode=0o700, parents=True, exist_ok=True)
    if not private_dir(base):
        print('cache: unowned build directory, automatic rotation disabled', flush=True)
        yield None
        return
    fd = os.open(base, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        if exclusive(fd):
            try:
                dirs = generations(base)
                if not dirs:
                    generation(base, 0)
                size = allocated(base)
                print(f'cache: before {size / 2**30:.2f} GiB, free {shutil.disk_usage(root).free / 2**30:.2f} GiB', flush=True)
                if dirs and size > HIGH:
                    trim(base, dirs[-1])
            except ERRORS as exc:
                cleanup_error(exc)
        # Re-read after acquiring the shared lock. Lock conversion is not
        # atomic on every platform. Hold this lock until the child exits.
        fcntl.flock(fd, fcntl.LOCK_SH)
        dirs = generations(base)
        current = dirs[-1] if dirs else generation(base, 0)
        if not owned(current):
            yield None
            return
        print(f'cache: using {current.name}', flush=True)
        yield current
        if exclusive(fd):
            try:
                trim(base, current)
            except ERRORS as exc:
                cleanup_error(exc)
    finally:
        os.close(fd)


def clean_builds(root, action, dry_run):
    base = root / '.zig-cache' / 'test-builds'
    if not base.exists():
        return
    if not private_dir(base) or os.environ.get('ZIG_LOCAL_CACHE_DIR'):
        print('cache: skipped external or unowned build cache')
        return
    fd = os.open(base, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        if not exclusive(fd):
            print('cache: skipped builds (runner active)')
            return
        dirs = generations(base)
        if dirs:
            trim(base, dirs[-1], action=action, dry_run=dry_run)
    finally:
        os.close(fd)
