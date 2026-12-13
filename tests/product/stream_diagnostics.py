"""Linux-only measurements for the owned loopback streaming fixture."""
import argparse
from collections import Counter
import json
import os
from pathlib import Path
import sys
import tempfile
import threading
import time

import daemon_mock as fixture

STAGES = ('sent', 'parsed', 'owner', 'queued', 'received', 'applied', 'draw', 'ready', 'write', 'batch_read', 'observed')
INTERVAL = 0.05
TICKS_PER_SECOND = os.sysconf('SC_CLK_TCK')
PRESSURE = ('cpu', 'memory', 'io')
ROLES = ('frontend', 'worker', 'observer')


def counter(path, prefix, index):
    """Unavailable PSI/schedstat counters must not look like zero pressure."""
    try:
        with open(path) as source:
            line = next(line for line in source if line.startswith(prefix))
        return int(line.split()[index].split('=')[-1])
    except (OSError, StopIteration, ValueError, IndexError):
        return None


def process_counters(pid):
    """Total process CPU ticks and main-thread scheduler counters."""
    try:
        # Command names may contain spaces and parentheses. After the last
        # closing parenthesis fields 14 and 15 are positions 11 and 12.
        fields = Path(f'/proc/{pid}/stat').read_text().rsplit(')', 1)[1].split()
        cpu = int(fields[11]) + int(fields[12])
    except (OSError, ValueError, IndexError):
        cpu = None
    try:
        runtime, wait, slices = map(int, Path(f'/proc/{pid}/schedstat').read_text().split())
    except (OSError, ValueError):
        runtime = wait = slices = None
    return cpu, runtime, wait, slices


def sample(pids):
    # The last two /proc/stat columns are already included in user/nice.
    with open('/proc/stat') as source:
        ticks = list(map(int, source.readline().split()[1:9]))
    stats = dict(ticks=sum(ticks), idle=ticks[3], iowait=ticks[4],
                 available_kib=counter('/proc/meminfo', 'MemAvailable:', 1))
    for name in PRESSURE:
        stats[name] = counter('/proc/pressure/' + name, 'some ', -1)
    for role, pid in pids.items():
        cpu, runtime, wait, slices = process_counters(pid)
        stats.update({role + '_ticks': cpu, role + '_runtime': runtime,
                      role: wait, role + '_slices': slices})
    stats['at'] = time.monotonic_ns()
    return stats


def window(left, right, origin):
    def delta(name):
        a, b = left.get(name), right.get(name)
        return b - a if None not in (a, b) and b >= a else None

    elapsed = delta('at')
    duration_ms = round(elapsed / 1e6, 3) if elapsed is not None else 0
    if duration_ms <= 0:
        raise ValueError('host sample interval must have a positive duration')
    ticks = delta('ticks')
    busy = None
    if ticks and delta('iowait') is not None and delta('idle') is not None:
        busy = round(100 * (ticks - delta('idle') - delta('iowait')) / ticks, 2)
    row = dict(start_ms=round((left['at'] - origin) / 1e6, 3),
               duration_ms=duration_ms, cpu_busy_pct=busy,
               available_kib=right['available_kib'])
    for name in PRESSURE:
        us = delta(name)
        # PSI totals can update in batches. Keep raw deltas for short windows.
        row[name + '_pressure_ms'] = us / 1000 if us is not None else None
    for role in ROLES:
        ticks = delta(role + '_ticks')
        row[role + '_cpu_ms'] = ticks * 1000 / TICKS_PER_SECOND if ticks is not None else None
        row[role + '_slices'] = delta(role + '_slices')
        runtime = delta(role + '_runtime')
        row[role + '_main_ms'] = round(runtime / 1e6, 3) if runtime is not None else None
        ns = delta(role)
        row[role + '_wait_ms'] = round(ns / 1e6, 3) if ns is not None else None
    return row


class Probe:
    def __init__(self):
        self.observed = []
        self.batch_reads = []
        self.last_read = 0
        self.snapshots = []
        self.stop = threading.Event()
        self.thread = None
        self.error = None

    def start(self, case, client, sent):
        client.stream_probe = self
        self.logs = case.workspace.logs
        self.sent = sent
        self.pids = dict(frontend=client.proc.pid, observer=os.getpid())
        self.parent = case.daemon.proc.pid if case.daemon else client.proc.pid
        self.snapshots.append(sample(self.pids))
        self.thread = threading.Thread(target=self.collect, daemon=True)
        self.thread.start()

    def observe(self, count, observed):
        # One screen check can cover several reads. Attribute all newly
        # observed markers to the last read before that screen check.
        self.batch_reads.extend([self.last_read] * count)
        self.observed.extend([round(observed * 1e9)] * count)

    def collect(self):
        try:
            while not self.stop.wait(INTERVAL):
                if 'worker' not in self.pids:
                    children = fixture.children_of(self.parent)
                    if len(children) == 1:
                        self.pids['worker'] = children.pop()
                self.snapshots.append(sample(self.pids))
        except Exception as exc:
            self.error = exc

    def close(self):
        self.stop.set()
        if self.thread:
            self.thread.join()

    def report(self, result):
        if self.error:
            raise self.error
        count = result['chunks']
        times = {'sent': [round(t * 1e9) for t in self.sent],
                 'batch_read': self.batch_reads, 'observed': self.observed}
        for path in self.logs.glob('stages-*.json'):
            for stage, stamps in json.loads(path.read_text()).items():
                if not any(stamps):
                    continue
                if stage in times or stage not in STAGES:
                    raise ValueError(f'unexpected or duplicate stage {stage}')
                if stage == 'owner' and path.stem != f"stages-{self.pids.get('worker')}":
                    # Never label another process as the worker.
                    for snapshot in self.snapshots:
                        for key in ('worker', 'worker_ticks', 'worker_slices', 'worker_runtime'):
                            snapshot.pop(key, None)
                times[stage] = stamps
        metrics, rows = analyze(times, count)
        origin, end = times['sent'][0], times['observed'][-1]
        windows = [window(a, b, origin) for a, b in zip(self.snapshots, self.snapshots[1:])
                   if b['at'] > origin and a['at'] < end]
        if not windows or self.snapshots[-1]['at'] < end:
            raise ValueError('incomplete host samples')
        visibility = result['visibility_latency']
        if abs(metrics['sent_to_observed']['p95'] - visibility['p95_ms']) > 0.0011:
            raise ValueError('stream probe and PTY fixture disagree on P95')
        summary = summarize(rows, windows, visibility['target_ms'])
        summary['content_frames'] = len(set(times['write']))
        summary['visible_updates'] = result['visible_updates']
        summary['max_pending_chunks'] = result['max_pending_chunks']
        return dict(visibility=visibility, stages_ms=metrics, summary=summary,
                    chunks=rows, host_windows=windows)


def overlaps(w, start, end):
    return start < w['start_ms'] + w['duration_ms'] and end > w['start_ms']


def slowest_chunk(rows, windows):
    index, row = max(enumerate(rows), key=lambda item: item[1][-1] - item[1][0])
    i = max(range(len(row) - 1), key=lambda j: row[j + 1] - row[j])
    start, end = row[i] / 1e6, row[i + 1] / 1e6
    # Keep indices into host_windows so a stall can be checked against each
    # process, including the PTY reader. Whole-window totals are only context.
    indices = [n for n, w in enumerate(windows) if overlaps(w, start, end)]
    return dict(index=index, latency_ms=round((row[-1] - row[0]) / 1e6, 3),
                stage=STAGES[i] + '_to_' + STAGES[i + 1], stage_ms=round(end - start, 3),
                host_windows=indices, host=host_summary([windows[n] for n in indices]))


def summarize(rows, windows, target_ms):
    slow = Counter()
    late = []
    for row in rows:
        if row[-1] - row[0] > target_ms * 1e6:
            # Sent markers are in source order. Merge overlapping slow spans
            # so one late batch does not count as many distinct stalls.
            start, end = row[0] / 1e6, row[-1] / 1e6
            if late and start < late[-1][1]:
                late[-1] = (late[-1][0], max(late[-1][1], end))
            else:
                late.append((start, end))
            longest = max(range(len(row) - 1), key=lambda i: row[i + 1] - row[i])
            slow[STAGES[longest] + '_to_' + STAGES[longest + 1]] += 1

    # Count each host interval once, even when a repaint covers many chunks.
    during = []
    other = []
    for w in windows:
        touches = any(overlaps(w, start, end) for start, end in late)
        (during if touches else other).append(w)
    return dict(host=host_summary(windows), during_slow=host_summary(during),
                outside_slow=host_summary(other), over_target=sum(slow.values()),
                slow_intervals=len(late), slowest=slowest_chunk(rows, windows),
                longest_stage_over_target=dict(slow.most_common()))


def host_summary(windows):
    def average(key):
        valid = [w for w in windows if w[key] is not None]
        if not valid:
            return None
        # Weight percentages by elapsed time. For cumulative counters use
        # only intervals where both samples were available.
        duration = sum(w['duration_ms'] for w in valid)
        total = sum(w[key] * (w['duration_ms'] if key.endswith('_pct') else 100) for w in valid)
        return round(total / duration, 2)

    host = {'windows': len(windows), 'cpu_busy_pct': average('cpu_busy_pct'),
            'available_min_kib': min((w['available_kib'] for w in windows
                                      if w['available_kib'] is not None), default=None)}
    for name in PRESSURE:
        host[name + '_pressure_pct'] = average(name + '_pressure_ms')
    for role in ROLES:
        host[role + '_wait_pct'] = average(role + '_wait_ms')
        for key in (role + '_cpu_ms', role + '_main_ms', role + '_slices'):
            valid = [w[key] for w in windows if w[key] is not None]
            host[key] = round(sum(valid), 3) if valid else None
    return host


def distribution(values):
    values = sorted(values)
    return {'p50': round(values[len(values) // 2] / 1e6, 3),
            'p95': round(values[(len(values) * 95 - 1) // 100] / 1e6, 3),
            'p99': round(values[(len(values) * 99 - 1) // 100] / 1e6, 3),
            'max': round(values[-1] / 1e6, 3)}


def analyze(times, count):
    for name in STAGES:
        stamps = times.get(name, ())
        if count <= 0 or len(stamps) != count or any(t <= 0 for t in stamps):
            raise ValueError(f'incomplete stream probe at {name}')
        # Coalesced chunks can share a timestamp, but cannot move backwards.
        if any(a > b for a, b in zip(stamps, stamps[1:])):
            raise ValueError(f'out-of-order stream probe at {name}')
    spans = {}
    pairs = list(zip(STAGES, STAGES[1:]))
    for before, after in pairs + [('sent', 'write'), ('write', 'observed'), ('sent', 'observed')]:
        values = [b - a for a, b in zip(times[before], times[after])]
        if min(values) < 0:
            raise ValueError(f'reversed {before} to {after} at sequence {values.index(min(values))}')
        spans[before + '_to_' + after] = distribution(values)
    origin = times['sent'][0]
    rows = [[times[name][i] - origin for name in STAGES] for i in range(count)]
    return spans, rows


def main():
    if sys.platform != 'linux' or not __debug__:
        raise SystemExit('requires Linux and enabled Python assertions')
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('app', type=Path)
    parser.add_argument('report', type=Path, nargs='?', help='new private JSON report')
    args = parser.parse_args()
    if args.report and args.report.exists():
        parser.error('report file already exists')
    runs = []
    for daemon in (False, True):
        with tempfile.TemporaryDirectory(prefix='thin-probe-') as base:
            probe = Probe()
            try:
                result = fixture.case_streaming(str(args.app.resolve(strict=True)), Path(base),
                                                daemon=daemon, probe=probe)
            finally:
                probe.close()
            run = probe.report(result)
            runs.append(run)
            print('STREAM_STAGES ' + json.dumps(dict(mode=run['visibility']['mode'],
                  samples=len(run['chunks']), stages_ms=run['stages_ms'])), flush=True)
            print('STREAM_HOST ' + json.dumps(dict(mode=run['visibility']['mode'], **run['summary'])), flush=True)
    if args.report:
        fd = os.open(args.report, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(fd, 'w') as out:
            json.dump(dict(columns_ns=STAGES, runs=runs), out)


if __name__ == '__main__':
    main()
