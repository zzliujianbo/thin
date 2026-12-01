"""Pipe-table tests for resize_viewport_mock's isolated tmux and Chat fixture."""
import json
import shlex
import unicodedata


# The first row is deliberately wider than its headings. The later, very long
# third cell cannot participate in the initial estimate: it hasn't been sent.
HEADER = '| 项目 | Qty | 说明 |'
RULE = '|:---|---:|:---|'
FIRST_NAME = 'Alpha中国Node'
FIRST = f'| {FIRST_NAME} | 137 | first-note |'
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

    header, rule, first, *late = NARROW if srv.table_width == 12 else (HEADER, RULE, FIRST, *MIDDLE, LAST)
    emit(BEGIN + '\n\n' + '\n'.join((header, rule, first[:3])))
    assert srv.table_gates[0].wait(10), 'initial delta not observed on the PTY'
    emit(first[3:] + '\n')
    assert srv.table_gates[1].wait(10), 'first complete data row not observed on the PTY'
    emit('\n'.join(late[:-1]) + '\n')
    assert srv.table_gates[2].wait(10), 'middle rows not observed on the PTY'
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
        y, visible, dead = map(int, tm('display-message', '-p', '-t', name, '#{cursor_y} #{cursor_flag} #{pane_dead}').split())
        grid = rows(name)
        return visible and not dead and y < len(grid) and grid[y].rstrip().endswith('>')

    def transcript(name):
        return rows(name, '-S', '-')

    def table(name):
        lines = transcript(name)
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

    launch('live', 10)
    submit('live', PROMPT)
    wait(lambda: BEGIN in transcript('live'), 'initial SSE delta not displayed')
    srv.table_gates[0].set()
    if narrow:
        def raw_prefix(count):
            lines = transcript('live')
            return BEGIN in lines and ''.join(lines[lines.index(BEGIN)+1:]).startswith(''.join(NARROW[:count]))
        wait(lambda: raw_prefix(3), 'narrow first row not literal before later SSE')
    else:
        wait(lambda: through('first-note'), 'first data row withheld until table end')
        prefix = through('first-note')
        body = [line for line in prefix if line.strip()]
        assert len(body) == 3 and fields(body[0]) == ['项目', 'Qty', '说明'] and fields(body[2]) == [FIRST_NAME, '137', 'first-note'], 'first row or header split/lost'
        assert all(cell and set(cell) == {'-'} for cell in fields(body[1])), 'missing dashed column separator'
        marks = pipes(body[0])
        assert all(pipes(line) == marks for line in body), 'first data and header pipes disagree in terminal cells'
    srv.table_gates[1].set()
    if narrow:
        wait(lambda: raw_prefix(4), 'narrow later row not streamed')
    else:
        wait(lambda: through('step13') and not any('first-note' in line for line in rows('live')), 'first data row never entered native scrollback')
        pinned = through('first-note')
        assert pinned == prefix, 'old table prefix changed as later rows arrived'
    srv.table_gates[2].set()
    wait(lambda: END in transcript('live') and idle('live'), 'table did not finish')
    physical = table('live')
    data = [line for line in physical if line.strip()]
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
        assert through('first-note') == pinned, 'long final row rewrote the scrollback prefix'
        assert all(pipes(line) == marks for line in data), 'a later row moved the column boundaries'
        first_at = next(i for i, line in enumerate(data) if 'first-note' in line)
        cells = [fields(line) for line in data[first_at:]]
        short = [[FIRST_NAME, '137', 'first-note']] + [[f'B{i:02}', '7', f'step{i:02}'] for i in range(len(MIDDLE))]
        assert cells[:len(short)] == short, 'middle rows lost, duplicated or reordered'
        tail = cells[len(short):]
        assert len(tail) > 1 and tail[0][:2] == ['尾Z', '42'] and all(row[:2] == ['', ''] for row in tail[1:]), 'long cell spilled outside its column'
        assert ''.join(row[2] for row in tail) == LONG, 'wrapped description lost, duplicated or reordered text'
        qty = [line.split('|')[1].rstrip() for line in data[first_at:first_at + len(short) + 1]]
        assert len({len(cell) for cell in qty}) == 1, 'quantities do not share a right edge'
    closed('live')

    # Cold /resume in a different PTY exercises static rendering of canonical
    # history, not the stream's already committed rows. Width is unchanged.
    launch('saved', 100)
    submit('saved', '/resume')
    # The selected title is followed by a timestamp (clipped at 12 columns).
    wait(lambda: any(line.split()[:2] == ['>', PROMPT] for line in rows('saved')), 'owned checkpoint not selected')
    tm('send-keys', '-t', 'saved', 'Enter')
    wait(lambda: END in transcript('saved') and idle('saved'), 'static history not displayed')
    assert table('saved') == physical, 'static and streaming physical table rows differ'
    closed('saved')
    assert srv.table_requests == 1, 'restore issued inference'
    print(f'PASS pipe-table: columns={width}, gated live PTY, exact cold restore, one main POST')
