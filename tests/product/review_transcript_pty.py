"""Owned PTYs for review_mock.mjs's one-request review transcript fixture."""
from contextlib import closing
from pathlib import Path
import re
import sys

from resume_menu_mock import Terminal, FRAME_END, SYNC_BEGIN, read_title, split_saved_commands
from daemon_mock import assert_live_project, wait_checkpoint
from idle_enter_mock import CSI


def assert_no_expansion(stream, phase):
    # Screen skips CJK; inspect all PTY writes, not just the last visible frame.
    text = CSI.sub(b'', stream).replace(b'\r', b'').replace(b'\n', b'')
    for fragment in ('请审查当前项目', '注明文件', '不要改审其他提交'):
        assert fragment.encode() not in text, f'{phase}: expanded prompt fragment {fragment!r}'


def main(app, home, project, runtime):
    answer = 'review-fixture-complete'
    runtime.mkdir(mode=0o700)
    with closing(Terminal(app, home, project, runtime)) as live:
        live.pump(live.idle, 'review startup')
        mark = len(live.data)
        live.send(b'/review\r')
        live.pump(lambda: live.idle() and answer in live.body_rows() and '/review' in live.body_rows(),
                  'completed review and submitted command card')
        rows = live.body_rows()
        assert [r for r in rows if r in ('/review', answer)] == ['/review', answer]
        checkpoint = wait_checkpoint(project, answer)
        assert_live_project(home, project, checkpoint.stem, 'foreground')
        live.send(b'\x04')
        live.pump(lambda: live.child.poll() is not None, 'review owner exited')
        assert live.child.wait() == 0 and b'fixture-secret-never-log' not in live.data
        assert_no_expansion(live.data[mark:], 'live')

    assert list(checkpoint.parent.glob('*.session')) == [checkpoint] and re.fullmatch('[a-f0-9]{32}', checkpoint.stem)
    ledger = checkpoint.with_suffix('.commands')
    before = ledger.read_bytes()
    assert before == b'\x01', 'expected just the submitted /review command code'
    (runtime.parent / 'cold').touch(exist_ok=False)  # HTTP mock rejects even auxiliary requests after this point.
    # Title is optional: review instructions are not a user-authored title.
    title = read_title(checkpoint.parent, checkpoint.stem) if checkpoint.with_suffix('.title').exists() else ''
    boundary = (f'Resumed: {title}' if title else f'Resumed session {checkpoint.stem[:8]}').encode()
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
        cold.pump(lambda: cold.idle() and boundary in cold.data[mark:] and answer in cold.body_rows()
                  and '/review' in cold.body_rows(), 'restored review label and original answer in fresh PTY')
        rows = cold.body_rows()
        saved, content = split_saved_commands(rows)
        assert rows.count('/review') == 1 and content.count(answer) == 1
        assert saved == ['/review'] or (not saved and content.index('/review') < content.index(answer))
        assert_live_project(home, project, checkpoint.stem, 'foreground')
        cold.send(b'\x04')
        cold.pump(lambda: cold.child.poll() is not None, 'restored review exited')
        assert cold.child.wait() == 0 and b'fixture-secret-never-log' not in cold.data
        # Only bytes after selecting the checkpoint; picker titles are metadata.
        assert_no_expansion(cold.data[mark:], 'cold restore')
    assert ledger.read_bytes() == before, 'cold restore recorded another review'


if __name__ == '__main__':
    main(sys.argv[1], *map(Path, sys.argv[2:]))
