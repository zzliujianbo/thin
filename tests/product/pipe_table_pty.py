"""Pipe-table tests for resize_viewport_mock's isolated tmux and Chat fixture."""
import json
import re
import shlex
import threading
import unicodedata
from composer_fixture import empty_at, prefix


# The first rows widen different columns. The last one arrives well beyond
# the viewport and needs all remaining space in the description column.
HEADER = '| 项目 | Qty | 说明 |'
RULE = '|:---|---:|:---|'
FIRST_NAME = 'Alpha中国Node'
FIRST = f'| {FIRST_NAME} | 137 | first-note |'
SECOND_NAME = 'SecondNameWiderThanFirst'
SECOND = f'| {SECOND_NAME} | 7 | second-note |'
THIRD = '| C | 123456 | third-note |'
MIDDLE = [f'| B{i:02} | 7 | step{i:02} |' for i in range(14)]
LONG = '始' + ''.join(f'D{i:02}中' for i in range(75)) + '末'
LAST = f'| 尾Z | 42 | {LONG} |'
# Even one cell per field plus seven internal pipes cannot fit at 12 columns.
NARROW = ('|甲|B|C|D|E|F|G|H|', '|' + '---|' * 7 + '---:|',
          '|中A|2|c|d|e|f|g|137|', '|B|3|h|i|j|k|l|7|', '|尾|4|m|n|o|p|q|42|')
BEGIN, END = 'TblStart', 'TblEnd'
PROMPT = 'tbl'


def serve(handler, body):
    assert handler.path == '/v1/chat/completions' and body['stream'] is True
    assert body['messages'][-1]['content'] == PROMPT
    assert handler.headers['Authorization'] == 'Bearer owned-fake-only'
    srv = handler.server
    srv.table_requests += 1
    assert srv.table_requests == 1, 'restore or fixture issued an extra inference'
    handler.send_response(200)
    handler.send_header('Content-Type', 'text/event-stream')
    handler.end_headers()

    def emit(content, finish=None):
        chunk = {'choices': [{'index': 0, 'delta': {'content': content} if content else {}, 'finish_reason': finish}]}
        handler.wfile.write(('data: ' + json.dumps(chunk) + '\n\n').encode())
        handler.wfile.flush()

    narrow = srv.table_width == 12
    header, rule, first, *late = NARROW if narrow else (HEADER, RULE, FIRST, SECOND, THIRD, *MIDDLE, LAST)
    emit(BEGIN + '\n\n' + '\n'.join((header, rule, first[:3])))
    assert srv.table_gates[0].wait(10), 'initial delta not observed on the PTY'
    emit(first[3:] + '\n')
    assert srv.table_gates[1].wait(10), 'first complete data row not observed on the PTY'
    if not narrow:
        for gate in srv.table_gates[2:4]:
            emit(late.pop(0) + '\n')
            assert gate.wait(10), 'sample layout not observed on the PTY'
    emit('\n'.join(late[:-1]) + '\n')
    assert srv.table_gates[-1].wait(10), 'middle rows not observed on the PTY'
    emit(late[-1] + '\n\n' + END)
    srv.suggestions.complete(body)
    emit('', 'stop')
    handler.wfile.write(b'data: [DONE]\n\n')


def check(tm, wait, srv, project, app):
    width = srv.table_width
    narrow = width == 12

    def launch(name, height):
        tm('new-session', '-d', '-s', name, '-x', str(width), '-y', str(height), '-c', str(project), shlex.quote(app))
        wait(lambda: idle(name), 'table startup composer missing')

    def rows(name, *flags):
        return tm('capture-pane', '-p', *flags, '-t', name).splitlines()

    def idle(name):
        y, x, visible, dead = map(int, tm('display-message', '-p', '-t', name, '#{cursor_y} #{cursor_x} #{cursor_flag} #{pane_dead}').split())
        grid = rows(name)
        return visible and not dead and y < len(grid) and empty_at(grid[y], x, prefix(width, project.name))

    def transcript(name):
        return rows(name, '-S', '-')

    def check_user_card(name):
        # tmux serializes BOTH printed and erased colored cells with -e -N;
        # -N -T distinguishes actually written spaces from the unprinted tail.
        capture = ('-S', '-')
        logical = rows(name, *capture, '-N', '-T')
        assert logical.count(PROMPT) == 1, 'missing user row or selectable filler after prompt'
        painted = rows(name, *capture, '-e', '-N')[logical.index(PROMPT)]
        bg = None
        cells = []
        for part in re.split(r'(\x1b\[[0-9;]*m)', painted):
            if not part.startswith('\x1b'):
                cells.extend([bg] * len(part))  # This fixture's short prompt is ASCII.
                continue
            args = iter(map(int, (part[2:-1] or '0').split(';')))
            for attr in args:
                if attr in (0, 49):
                    bg = None
                elif attr in (38, 48):
                    mode = next(args)
                    color = tuple(next(args) for _ in range(3 if mode == 2 else 1))
                    if attr == 48:
                        bg = color
        assert cells and cells[0] == (38, 46, 50), f'{name} unexpected user background color'
        assert cells == [cells[0]] * width, f'{name} user background ends before physical margin'

    def table(name, *flags):
        # tmux -J preserves trailing padding; only trim that padding, not indent.
        lines = [line.rstrip(' ') for line in rows(name, '-S', '-', *flags)]
        assert lines.count(BEGIN) == lines.count(END) == 1, 'table transcript missing or duplicated'
        return lines[lines.index(BEGIN) + 1:lines.index(END)]

    def submit(name, text):
        tm('send-keys', '-t', name, '-l', text)
        tm('send-keys', '-t', name, 'Enter')

    def closed(name):
        tm('send-keys', '-t', name, 'C-d')
        wait(lambda: tm('display-message', '-p', '-t', name, '#{pane_dead}').strip() == '1', 'table session did not exit')

    def pipes(line):
        col, marks = 0, []
        for ch in line:
            if ch == '|':
                marks.append(col)
            col += 2 if unicodedata.east_asian_width(ch) in ('W', 'F') else 1
        assert len(marks) == 2, 'three unframed columns need exactly two literal separators'
        return tuple(marks)

    def fields(line):
        return [cell.strip() for cell in line.split('|')]

    def through(needle):
        lines = transcript('live')
        if BEGIN not in lines:
            return []
        lines = lines[lines.index(BEGIN) + 1:]
        return lines[:next((i + 1 for i, line in enumerate(lines) if needle in line), 0)]

    if not narrow:
        srv.table_gates.extend((threading.Event(), threading.Event()))
    launch('live', 10 if narrow else 20)
    submit('live', PROMPT)
    if narrow:
        # The beginning is already above the live preview on a 10-row
        # screen. Observe each new suffix before allowing another delta.
        wait(lambda: (NARROW[1] + NARROW[2][:3]) in ''.join(rows('live')), 'initial narrow delta missing')
        assert BEGIN not in transcript('live'), 'live table preview entered scrollback'
    else:
        wait(lambda: BEGIN in transcript('live'), 'initial SSE delta not displayed')
    if not narrow:
        # A partial sample must stay a mutable literal preview, not freeze a
        # header-only layout before the rest of FIRST_NAME arrives.
        wait(lambda: through(FIRST[:3]) == ['', HEADER, RULE, FIRST[:3]], 'incomplete sample did not remain literal')
    srv.table_gates[0].set()
    if narrow:
        def raw_tail(count):
            return ''.join(NARROW[count-2:count]) in ''.join(rows('live'))
        wait(lambda: raw_tail(3), 'narrow first row not literal before later SSE')
    else:
        wait(lambda: through('first-note'), 'first data row withheld until table end')
        preview_rows = through('first-note')
        assert preview_rows[:1] == [''], 'expected one paragraph break before the table'
        body = preview_rows[1:]
        assert len(body) == 3 and fields(body[0]) == ['项目', 'Qty', '说明'] and fields(body[2]) == [FIRST_NAME, '137', 'first-note'], 'first row or header split/lost'
        # 13 display cells for Alpha中国Node, 4 for Qty, 10 for first-note,
        # plus two three-cell gutters. No rule or column extends to the pane edge.
        assert body[1] == '-' * 14 + '|' + '-' * 6 + '|' + '-' * 11 and len(body[1]) < width, 'expected content-sized rule'
        assert body[0].startswith('项目') and body[2].startswith(FIRST_NAME), 'left column gained indentation'
        marks = pipes(body[0])
        assert all(pipes(line) == marks for line in body), 'first data and header pipes disagree in terminal cells'
    srv.table_gates[1].set()
    if narrow:
        wait(lambda: raw_tail(4), 'narrow later row not streamed')
    else:
        def sample_prefix(note, expected_count):
            preview = through(note)
            assert len(preview) == expected_count and preview[0] == '', 'provisional redraw lost or duplicated rows'
            sample = preview[1:]
            boundaries = pipes(sample[0])
            assert all(pipes(line) == boundaries for line in sample), 'sample pipes do not align'
            rule = sample[1]
            assert set(rule) == {'-', '|'} and len(rule) < width and all(line == rule for line in sample[1::2]), 'expected compact row dividers'
            return preview, boundaries

        wait(lambda: through('second-note'), 'wider second sample withheld')
        second, wider_marks = sample_prefix('second-note', 6)
        assert wider_marks[0] - marks[0] == len(SECOND_NAME) - 13, 'second row did not widen first column in preview'
        assert len(second[2]) == len(SECOND_NAME) + 4 + len('second-note') + 6, 'second sample did not remain content-sized'
        assert fields(second[-1]) == [SECOND_NAME, '7', 'second-note']
        srv.table_gates[2].set()
        wait(lambda: through('third-note'), 'third sample withheld')
        third, marks = sample_prefix('third-note', 8)
        assert marks == (wider_marks[0], wider_marks[1] + 2), 'third sample did not widen Qty to six cells'
        srv.table_gates[3].set()
        wait(lambda: any('step13' in line for line in rows('live')), 'middle rows withheld until the table ended')
        middle = next(line for line in rows('live') if 'step13' in line)
        assert pipes(middle) == marks and fields(middle) == ['B13', '7', 'step13'], 'middle preview lost alignment'
    srv.table_gates[-1].set()
    wait(lambda: END in transcript('live') and idle('live'), 'table did not finish')
    check_user_card('live')
    physical = table('live')
    assert physical[:1] == physical[-1:] == [''], 'missing paragraph break before or after table'
    data = physical[1:-1]
    assert all(data), 'extra blank physical row in native table history'
    if narrow:
        # Each original line ends separately. Soft wrapping can split it but
        # may not discard/add any character, including delimiter punctuation.
        pos = 0
        for original in NARROW:
            text = ''
            while len(text) < len(original) and pos < len(data):
                text += data[pos]
                pos += 1
            assert text == original, 'narrow fallback altered a source row'
        assert pos == len(data), 'extra narrow table rows'
    else:
        assert table('live', '-J') == physical, 'native selection joined separate aligned table rows'
        assert through('third-note')[1::2] == third[1::2], 'earlier text changed after the last column grew'
        assert all(pipes(line) == marks for line in data), 'a later row moved the column boundaries'
        rule = third[2].ljust(width, '-')
        assert data[1] == rule, 'late description did not expand the table to the physical margin'
        first_at = next(i for i, line in enumerate(data) if 'first-note' in line)
        short = [[FIRST_NAME, '137', 'first-note'], [SECOND_NAME, '7', 'second-note'], ['C', '123456', 'third-note']]
        short += [[f'B{i:02}', '7', f'step{i:02}'] for i in range(len(MIDDLE))]
        # Each short row is followed by exactly one rule before the next row.
        # The long final row has neither an internal rule nor a bottom border.
        for i, expected in enumerate(short):
            assert fields(data[first_at + 2*i]) == expected, 'middle rows lost, duplicated or reordered'
            assert data[first_at + 2*i + 1] == rule, 'missing or misplaced data-row divider'
        last_at = first_at + 2*len(short)
        tail = [fields(line) for line in data[last_at:]]
        assert len(tail) > 1 and tail[0][:2] == ['尾Z', '42'] and all(row[:2] == ['', ''] for row in tail[1:]), 'long cell spilled outside its column'
        assert ''.join(row[2] for row in tail) == LONG, 'wrapped description lost, duplicated or reordered text'
        note_width = width - marks[1] - 2
        for current, following in zip(tail, tail[1:]):
            cells = sum(2 if unicodedata.east_asian_width(ch) in ('W', 'F') else 1 for ch in current[2])
            next_width = 2 if unicodedata.east_asian_width(following[2][0]) in ('W', 'F') else 1
            assert cells <= note_width < cells + next_width, 'description wrapped before reaching the last usable cell'
        for line in [data[0], *data[first_at:last_at + 1:2], *data[last_at + 1:]]:
            left, qty, note = line.split('|')
            assert left == left.strip().ljust(len(left)), 'left column changed indentation'
            assert qty == qty.strip().rjust(len(qty) - 1) + ' ', 'quantity does not reach its right aligned edge'
            assert note == ' ' + note.strip(), 'description changed indentation'
    closed('live')

    # Cold /resume in a different PTY exercises static rendering of canonical
    # history, not the stream's already committed rows. Width is unchanged.
    launch('saved', 100)
    submit('saved', '/resume')
    # The selected title is followed by a timestamp (clipped at 12 columns).
    wait(lambda: any(line.split()[:2] == ['>', PROMPT] for line in rows('saved')), 'owned checkpoint not selected')
    tm('send-keys', '-t', 'saved', 'Enter')
    wait(lambda: END in transcript('saved') and idle('saved'), 'static history not displayed')
    check_user_card('saved')
    assert table('saved') == physical, 'static and streaming physical table rows differ'
    closed('saved')
    assert srv.table_requests == 1, 'restore issued inference'
    print(f'PASS pipe-table: columns={width}, gated live PTY, exact cold restore, one main POST')
