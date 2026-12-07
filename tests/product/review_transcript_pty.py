"""Owned PTYs for review_mock.mjs's one-request review transcript fixture."""
from contextlib import closing
from pathlib import Path
import re
import sys

from resume_menu_mock import Terminal, FRAME_END, SYNC_BEGIN, split_saved_commands


def main(app, home, project, runtime):
    answer = 'review-fixture-complete'
    runtime.mkdir(mode=0o700)
    with closing(Terminal(app, home, project, runtime)) as live:
        live.pump(live.idle, 'review startup')
        mark = len(live.data)
        live.send(b'/review\r')
        live.pump(lambda: live.idle() and answer in live.body_rows() and live.body_rows().count('/review') == 1,
                  'review label remains outside empty composer alongside the answer')
        # This is the canonical review user prompt, not the slash label. The
        # HTTP mock checks the full prompt semantics independently.
        assert '请审查'.encode() in live.data[mark:]
        live.send(b'\x04')
        live.pump(lambda: live.child.poll() is not None, 'review owner exited')
        assert live.child.wait() == 0 and b'fixture-secret-never-log' not in live.data

    checkpoint, = (project / '.thin/sessions').glob('*.session')
    assert re.fullmatch('[a-f0-9]{32}', checkpoint.stem) and answer.encode() in checkpoint.read_bytes()
    ledger = checkpoint.with_suffix('.commands')
    before = ledger.read_bytes()
    assert before and b'fixture-secret-never-log' not in before
    (runtime.parent / 'cold').touch(exist_ok=False)  # HTTP mock rejects even auxiliary requests after this point.
    # Leave room for the CJK fallback title, original ID and picker time.
    with closing(Terminal(app, home, project, runtime, columns=240)) as cold:
        cold.pump(cold.idle, 'new review launcher')
        mark = len(cold.data)
        cold.send(b'/resume\r')
        # Only one checkpoint; do not assume its title fits or is ASCII.
        cold.pump(lambda: cold.data.endswith(FRAME_END) and cold.data.rfind(SYNC_BEGIN) >= mark and
                  any(re.match(r'> .*\d{4}-\d\d-\d\d \d\d:\d\d', ''.join(row)) for row in cold.screen.grid),
                  'cold review picker selection')
        mark = len(cold.data)
        cold.send(b'\r')
        cold.pump(lambda: cold.idle() and checkpoint.stem.encode() in cold.data[mark:] and
                  answer in cold.body_rows() and split_saved_commands(cold.body_rows())[0] == ['/review'],
                  'saved review label and original answer in fresh PTY')
        cold.send(b'\x04')
        cold.pump(lambda: cold.child.poll() is not None, 'restored review exited')
        assert cold.child.wait() == 0 and b'fixture-secret-never-log' not in cold.data
    assert ledger.read_bytes() == before, 'cold restore recorded another review'


if __name__ == '__main__':
    main(sys.argv[1], *map(Path, sys.argv[2:]))
