#!/usr/bin/env python3
"""Owned real-emulator resize regression: requires installed tmux, no packages.
python3 tests/product/resize_viewport_mock.py /absolute/path/to/thin [--wrap|--local-command|--pipe-table|--composer-shrink]
Uses only an owned foreground tmux server/socket, HOME/project and loopback.
--wrap also checks native selection line breaks in the mock assistant reply
using tmux's own wrap flags. No clipboard or GUI required.
Resize is passive by contract: the tmux/SSH client owns reflow of already
displayed cells, so this fixture no longer waits for an automatic viewport
restoration. It requires no repaint on size alone and then a fresh frame at the
new dimensions, with the draft preserved, on the next real edit.
"""
import http.server
import pipe_table_pty
from composer_fixture import with_context, empty_at, prefix
import json
import os
from pathlib import Path
import shlex
import subprocess
import sys
import tempfile
import threading
from suggestion_fixture import Suggestions
import time
import unicodedata


def _cell_width(character):
    if unicodedata.combining(character):
        return 0
    return 2 if unicodedata.east_asian_width(character) in ('W', 'F') else 1


def _take_cells(text, columns):
    """Prefix of `text` whose rendered width fits `columns` terminal cells."""
    if columns <= 0:
        return ''
    width = 0
    for index, character in enumerate(text):
        step = _cell_width(character)
        if width + step > columns:
            return text[:index]
        width += step
    return text


IDLE_PREFIX = prefix()


def _has_prefix(row, decoration=IDLE_PREFIX):
    # tmux's normal capture strips trailing spaces from an empty editor row.
    decoration = with_context(decoration, row)
    return row.startswith(decoration) or row == decoration.rstrip(' ')


def _logical_editor(rows, caret_column, decoration=IDLE_PREFIX):
    """One logical composer line from visible soft-wrapped rows.

    The first row carries the exact fixture decoration; continuation rows start
    at column zero and have no indentation. The last row is cut at the real
    caret cell before extraction: cells to its right are terminal padding or
    stale cells, never draft. Rows are joined without a newline because this
    fixture's draft has no hard line breaks. Internal spaces are editor bytes.
    """
    decoration = with_context(decoration, rows[0])
    if not rows[0].startswith(decoration):
        return None
    parts = []
    for index, raw in enumerate(rows):
        if index == len(rows) - 1:
            # An exact-width soft wrap captures an empty caret row. It belongs
            # to the editor, adds no input characters and must not discard the
            # preceding rows; a blank continuation row at the caret is accepted.
            if not raw.strip() and caret_column == 0:
                continue
            line = _take_cells(raw, caret_column)
        else:
            line = raw
        if index == 0:
            if len(line) < len(decoration):
                return None
            parts.append(line[len(decoration):])
        else:
            parts.append(line)
    return ''.join(parts)


def _check_editor_helper():
    prefix = 'fixture-model@project:--%> '
    assert _take_cells('世界🙂abc', 3) == '世' and _take_cells('世界🙂abc', 6) == '世界🙂'
    assert _logical_editor([prefix + 'abc', 'def'], 3) == 'abcdef'
    wide = '长模型@ nested D> '
    assert _logical_editor([wide + '测XY'], sum(map(_cell_width, wide + '测X')), wide) == '测X'
    assert _logical_editor([prefix + 'a  ', ' b '], 3) == 'a   b '
    assert _logical_editor(['transcript ' + prefix + 'draft'], 70) is None
    assert not _has_prefix('fixture-model  project  draft')
    assert not _has_prefix('(—) ' + prefix + 'draft')
    assert _has_prefix('fixture-model@project:--% ! true', decoration='fixture-model@project:--% ! ')
    assert not _has_prefix('fixture-model  project ! true', decoration='fixture-model@project:--% ! ')
    assert _logical_editor([prefix + '世界-', 'END'], 3) == '世界-END'
    typed = _logical_editor([prefix + '世界-', 'ENDQ'], 4)
    assert typed.endswith('世界-END' + 'Q'), typed
    restored = _logical_editor([prefix + '世界-', 'END'], 3)
    assert restored.endswith('世界-END') and 'Q' not in restored, restored
    assert _logical_editor([prefix + '世界-', 'END' + 'X'], 3) == '世界-END'
    assert _logical_editor([prefix + '世界-', 'END'], 1) == '世界-E'
    assert _logical_editor([prefix + '世界🙂', 'x'], 7) == '世界🙂x'
    # Exactly-full wrap: the captured caret row is blank, not indented.
    assert _logical_editor([prefix + 'ENDQ', ''], 0) == 'ENDQ'
    assert _logical_editor([prefix + 'ENDQ', ''], 1) == 'ENDQ'
    assert _logical_editor([prefix + 'ENDQ', 'X'], 0) == 'ENDQ'


# The --wrap pane is 80 columns. Keep these probes ASCII so bytes, glyphs and
# cells agree. The first code line exactly fills a row but ends in a *source*
# newline; it must not join the next indented line.
# Exercise a tab before (not at) a wrap without changing the resize fixture's height.
BODY_SOURCE = 'key\t0000' + ''.join(f'body{i:04d}' for i in range(1, 24))
BODY_LINE = BODY_SOURCE.expandtabs(4)
BODY_NEXT = 'body-after-hard-break'
CODE_LINES = ('    ' + '0123456789' * 7 + 'ABCDEF', '        return selected')
CJK_LINE = '中文折行' * 13
WRAP_REPLY = '\n'.join(('selection-start', BODY_SOURCE, BODY_NEXT, CJK_LINE, '```', *CODE_LINES,
                        '```', 'wrap-history-ready'))


def check_native_selection(tm):
    capture = ('-S', '-200', '-t', 'owned:0.0')
    physical = tm('capture-pane', '-p', *capture)
    chunks = [BODY_LINE[i:i + 80] for i in range(0, len(BODY_LINE), 80)]
    assert '\n' + '\n'.join([*chunks, BODY_NEXT]) + '\n' in physical, 'body cells not at expected physical width'
    # -J joins only rows tmux marked as wrapped. Identical-looking rows drawn
    # with CRLF or cursor motion instead remain separate logical lines.
    logical = tm('capture-pane', '-p', '-J', *capture)
    assert f'\n{BODY_LINE}\n{BODY_NEXT}\n' in logical, 'body selection changed a soft wrap or source newline'
    assert f'\n{CJK_LINE}\n' in logical, 'selection split a wrapped CJK sentence'
    assert '\n' + '\n'.join(CODE_LINES) + '\n' in logical, 'code selection lost a hard newline or indentation'


# Each SSE delta is withheld until the controller sees the preceding screen in
# tmux. The observations do not depend on a spinner or arbitrary sleeps.
PREVIEW_PROMPT = 'check-inline-preview'
PREVIEW_SUFFIX = '直接使用' * 12  # Cross a physical row before the markup closes.
PREVIEW_BODY = '可以' + PREVIEW_SUFFIX
PREVIEW_STAGES = (
    ('reasoning_content', '正在推敲。', '正在推敲。'),
    ('content', '`可以', '`可以'),
    ('content', PREVIEW_SUFFIX, '`' + PREVIEW_BODY),
    ('content', '`', '`' + PREVIEW_BODY + '`'),  # The backtick run may still grow.
    ('content', '。', PREVIEW_BODY + '。'),
)


SHRINK_PARAGRAPHS = ('shrink-first-paragraph', '', 'shrink-last-paragraph')


def check_composer_shrink(tm, wait, caret, lines_now, composer, bottom):
    target = 'owned:0.0'
    label = 'bottom' if bottom else 'floating'

    def keys(*args):
        tm('send-keys', '-t', target, *args)

    def editor(text):
        if text:
            return composer(80, 24) == text
        y, x = caret()
        return empty_at(lines_now()[y], x, IDLE_PREFIX)

    def transcript():
        return tm('capture-pane', '-p', '-S', '-', '-t', target).splitlines()

    def prompt_index(rows):
        return next(i for i in reversed(range(len(rows))) if _has_prefix(rows[i]))

    keys('-l', 'wrap-history-seed')
    keys('Enter')
    wait(lambda: SHRINK_PARAGRAPHS[-1] in lines_now() and editor(''), f'{label}: ordinary answer did not finish')
    before = transcript()
    p = before.index(SHRINK_PARAGRAPHS[0])
    assert tuple(before[p:p + 3]) == SHRINK_PARAGRAPHS, f'{label}: seed lacks semantic paragraph break'
    baseline = prompt_index(before)
    baseline_y, prefix_width = caret()
    assert (baseline_y == 23 if bottom else baseline_y < 18), f'{label}: wrong starting caret row {baseline_y}'

    def selected():
        menu = lines_now()
        return any(line.startswith('> /') for line in menu) and any(
            line.lstrip('> ').startswith('/settings ') for line in menu
        )

    keys('-l', '/')
    wait(selected, f'{label}: real slash menu did not open')
    keys('Escape')
    wait(lambda: not selected() and editor('/'), f'{label}: Esc did not close menu with draft intact')
    keys('C-u')
    wait(lambda: editor(''), f'{label}: menu draft remained')

    def restored(phase, draft=''):
        rows = transcript()
        actual = prompt_index(rows)
        y, x = caret()
        # A full first row can still have an empty caret continuation. Logical
        # text equality alone doesn't prove we returned a physical editor row.
        assert (y, x) == (baseline_y, prefix_width + len(draft)), f'{label}/{phase}: single-row caret not restored'
        assert len(rows) == len(before) and actual == len(rows) - 24 + y, f'{label}/{phase}: history or visible prompt moved'
        assert actual == baseline, (f'{label}/{phase}: {actual - p - 3} rows between body and prompt, '
                                    f'expected {baseline - p - 3}; prompt native row {actual}, expected {baseline}')
        # The advisory thinking/status line below the committed turn can
        # legitimately change after a menu dismisses; the answer cannot.
        end = p + len(SHRINK_PARAGRAPHS)
        assert rows[:end] == before[:end] and not any(
            row in SHRINK_PARAGRAPHS[::2] for row in rows[end:]
        ), f'{label}/{phase}: committed transcript/paragraph gap changed or replayed'
        assert not any(row.strip() for row in rows[actual + 1:]), f'{label}/{phase}: stale cells below prompt'

    restored('menu-close')
    # Real bracketed paste: with the final x, the caret wraps to an empty
    # continuation; a single backspace must give that row back as well.
    first_row_cells = 80 - 1 - prefix_width  # Thin reserves the terminal's rightmost cell.
    fitted = 'k' * (first_row_cells - 1)     # One cell short *after* BSpace.
    cases = [('C-u', fitted + 'abc' * 69, '', 3), ('BSpace', fitted + 'x', fitted, 1)]
    for key, text, after, extra in (reversed(cases) if bottom else cases):
        origin_y, _ = caret()
        tm('set-buffer', '--', text)
        tm('paste-buffer', '-p', '-d', '-t', target)
        wait(lambda: editor(text), f'{label}/{key}: complete pasted editor not at caret')
        live = lines_now()
        y, x = caret()
        if key == 'BSpace':
            assert x == 0 and not live[y].strip(), f'{label}/{key}: paste did not land on an empty continuation'
        assert y - prompt_index(live) == extra, f'{label}/{key}: expected {extra} wrapped continuation rows'
        assert y == min(origin_y + extra, 23), f'{label}/{key}: grow did not follow live caret'
        keys(key)
        wait(lambda: editor(after), f'{label}/{key}: contracted draft not at caret')
        restored(key, after)
        if after:
            keys('C-u')
            wait(lambda: editor(''), f'{label}/{key}: one-line control draft did not clear')
    before_exit = transcript()[:baseline + 1]
    keys('C-d')
    wait(lambda: tm('display-message', '-p', '-t', target, '#{pane_dead}').strip() == '1',
         f'{label}: fixture did not exit')
    after_exit = transcript()
    assert after_exit[:baseline + 1] == before_exit and after_exit[baseline + 1:baseline + 4] == ['', 'Balance: unavailable', ''], f'{label}: exit replaced the composer or misplaced its balance'
    assert after_exit.count('Balance: unavailable') == 1, f'{label}: duplicate exit report'
    print(f'PASS composer-shrink: {label}, real slash dismissal, native transcript/paragraph gap, paste/C-u/BSpace')


class OwnedService(http.server.BaseHTTPRequestHandler):
    requests = 0
    failed = None
    allow_history_seed = False

    def log_message(self, *_):
        pass

    def do_GET(self):
        type(self).requests += 1
        self.send_error(500)

    def do_POST(self):
        try:
            length = int(self.headers.get('content-length', '0'))
            assert 0 < length <= 512 * 1024
            body = json.loads(self.rfile.read(length))
            messages = body.get('messages', [])
            preview_suggestion = (len(messages) == 2 and messages[0].get('role') == 'system'
                                  and messages[0]['content'].startswith('Suggest a next user message for Thin.')
                                  and json.loads(messages[1]['content']).get('question') == PREVIEW_PROMPT)
            if preview_suggestion:
                self.server.suggestion_arrived.set()
                # Gate only the final preview helper, not the history seed: none
                # of the long draft/resize sequence spends its 5s request budget.
                assert self.server.release_suggestion.wait(3), 'preview suggestion release timed out'
            if self.server.suggestions.reply(self, body):
                if preview_suggestion:
                    self.server.suggestion_replied.set()
                return
            if self.server.table_width:
                return pipe_table_pty.serve(self, body)
            type(self).requests += 1
            assert type(self).allow_history_seed
            turns = [message.get('content') for message in body.get('messages', []) if message.get('role') == 'user']
            preview = type(self).requests == 2 and turns[-1] == PREVIEW_PROMPT
            assert preview or (type(self).requests == 1 and turns[-1] == 'wrap-history-seed')
            self.send_response(200)
            self.send_header('Content-Type', 'text/event-stream')
            self.end_headers()
            def emit(delta, finish=None):
                chunk = {'choices': [{'index': 0, 'delta': delta, 'finish_reason': finish}]}
                if finish:
                    chunk['usage'] = {'prompt_tokens': 20, 'completion_tokens': 3, 'total_tokens': 23}
                self.wfile.write(('data: ' + json.dumps(chunk) + '\n\n').encode())
                self.wfile.flush()

            if preview:
                for (field, text, _), gate in zip(PREVIEW_STAGES, self.server.preview_gates):
                    emit({field: text})
                    assert gate.wait(10), 'preview stage was never displayed before the next delta'
            elif self.server.shrink_bottom is not None:
                filler = [f'body-line-{i:02}' for i in range(26)] if self.server.shrink_bottom else []
                emit({'content': '\n'.join([*filler, *SHRINK_PARAGRAPHS])})
            else:
                emit({'content': WRAP_REPLY})
            self.server.suggestions.complete(body)
            emit({}, 'stop')
            self.wfile.write(b'data: [DONE]\n\n')
        except Exception as exc:
            type(self).failed = exc
            self.send_error(500)


def run(app, wrap=False, local_command=False, table_width=None, shrink_bottom=None):
    OwnedService.requests = 0
    OwnedService.failed = None
    OwnedService.allow_history_seed = False
    httpd = http.server.ThreadingHTTPServer(('127.0.0.1', 0), OwnedService)
    httpd.suggestions = Suggestions()
    httpd.shrink_bottom = shrink_bottom
    httpd.table_width = table_width
    httpd.table_gates = [threading.Event() for _ in range(3)] if table_width else []
    httpd.table_requests = 0
    httpd.suggestion_arrived = threading.Event()
    httpd.release_suggestion = threading.Event()
    httpd.suggestion_replied = threading.Event()
    httpd.preview_gates = [threading.Event() for _ in PREVIEW_STAGES]
    thread = threading.Thread(target=httpd.serve_forever, daemon=True)
    thread.start()
    try:
        with tempfile.TemporaryDirectory(prefix='thin-viewport-', dir='/tmp') as tmp:
            root = Path(tmp)
            home, project = root / 'home', root / 'project'
            (home / '.thin').mkdir(parents=True)
            project.mkdir()
            config = {'llm': {'default': 'owned/fixture-model', 'providers': {'owned': {'base_url': f'http://127.0.0.1:{httpd.server_port}/v1', 'api_key_env': 'THIN_VIEW_KEY', 'models': {'fixture-model': {'protocol': 'chat', 'context_tokens': 32768}}}}}}
            cfg = home / '.thin/config.json'
            cfg.write_text(json.dumps(config))
            cfg.chmod(0o600)
            rc = root / 'tmux.conf'
            rc.write_text('set -g status off\nset -g default-terminal xterm-256color\nset -g history-limit 2000\nset -g remain-on-exit on\n')
            # The foreground starts its own AF_UNIX worker under
            # $XDG_RUNTIME_DIR/thin. An owned short base keeps every socket
            # inside this fixture instead of the shared /tmp/thin-<uid> fallback.
            runtime = root / 'r'
            runtime.mkdir(mode=0o700)
            assert runtime.is_absolute() and (runtime.stat().st_mode & 0o777) == 0o700, 'owned runtime must be an absolute 0700 directory'
            assert len(str(runtime)) + 14 + 32 + 5 <= 107, 'AF_UNIX socket path budget exceeded'
            env = {'PATH': '/usr/bin:/bin', 'HOME': str(home), 'XDG_RUNTIME_DIR': str(runtime), 'LANG': 'C.UTF-8', 'TERM': 'xterm-256color', 'THIN_VIEW_KEY': 'owned-fake-only'}
            base = ['tmux', '-S', str(root / 'sock'), '-f', str(rc)]
            # Foreground server remains our reapable child, not a daemon owned
            # by another session. No ambient socket/config or real user TTY.
            server = subprocess.Popen(base + ['-D'], env=env, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)

            def tm(*args):
                return subprocess.check_output(base + list(args), env=env, timeout=3, stderr=subprocess.PIPE).decode()

            def wait(predicate, message, timeout=3):
                end = time.monotonic() + timeout
                while not predicate():
                    assert server.poll() is None, 'owned emulator exited early'
                    assert time.monotonic() < end, message
                    time.sleep(.02)

            def caret():
                return tuple(map(int, tm('display-message', '-p', '-t', 'owned:0.0', '#{cursor_y} #{cursor_x}').split()))

            def pane_state(width, height):
                values = tm('display-message', '-p', '-t', 'owned:0.0', '#{pane_width} #{pane_height} #{cursor_y} #{cursor_x} #{cursor_flag} #{pane_dead}').split()
                if values[:2] != [str(width), str(height)]:
                    return None
                return tuple(map(int, values[2:]))

            def lines_now():
                return tm('capture-pane', '-p', '-t', 'owned:0.0').splitlines()

            def visible(width, height, marker='', allow_scrolled=False):
                """Locate the current end-position composer at the real caret."""
                state = pane_state(width, height)
                if state is None:
                    return False
                y, x, flag, dead = state
                if flag != 1 or dead != 0 or not 0 <= y < height:
                    return False
                lines = lines_now()
                if len(lines) != height:
                    return False
                near_rows = lines[max(0, y - 8):y + 1]
                # A marker may straddle a soft-wrap boundary; join the visible
                # editor rows before checking it instead of requiring one row.
                # A long scrolled editor may not show its first-row prompt.
                near = ''.join(near_rows)
                decoration = prefix(width)
                prompts = sum(_has_prefix(line, decoration) for line in lines)
                if not marker:
                    return prompts == 1 and empty_at(lines[y], x, decoration)
                if allow_scrolled:
                    return marker in near and prompts <= 1
                return marker in near and prompts == 1

            def dimensions(width, height):
                return tm('display-message', '-p', '-t', 'owned:0.0', '#{pane_width} #{pane_height}').split() == [str(width), str(height)]

            def quiet(interval=.22):
                # Longer than the removed 150ms repair debounce: a resize alone
                # must not redraw, fill or replay anything.
                before = tm('capture-pane', '-p', '-t', 'owned:0.0')
                time.sleep(interval)
                return before == tm('capture-pane', '-p', '-t', 'owned:0.0')

            def passive_resize(width, height):
                tm('resize-window', '-t', 'owned:0', '-x', str(width), '-y', str(height))
                wait(lambda: dimensions(width, height), f'resize {width}x{height} not delivered')
                # Exactly one quiescence interval: retrying would hide a one-time
                # repaint behind the following quiet window.
                assert quiet(), f'resize-only {width}x{height} repainted instead of staying passive'

            def composer(width, height):
                """Current logical editor line, located from the real cursor.

                Scrollback is excluded and so are stale composer rows left above
                by an earlier geometry: the client owns reflow of already
                displayed cells, so the nearest configured prompt at or above the cursor is
                the live editor. Its visible rows are soft wraps of one logical
                line, so only the first-row API decoration is removed and the
                caret cell bounds the last row instead of terminal padding.
                """
                state = pane_state(width, height)
                if state is None:
                    return None
                y, _x, flag, dead = state
                if flag != 1 or dead != 0 or not 0 <= y < height:
                    return None
                cursor_y, cursor_x = caret()
                if cursor_y != y:
                    return None
                # Preserve written spaces at wrap boundaries, not unwritten cells.
                lines = tm('capture-pane', '-p', '-N', '-T', '-t', 'owned:0.0').splitlines()
                if len(lines) != height:
                    return None
                decoration = prefix(width)
                rows = [index for index, line in enumerate(lines[:y + 1]) if _has_prefix(line, decoration)]
                if rows and y - rows[-1] <= 7:
                    return _logical_editor(lines[rows[-1]:y + 1], cursor_x, decoration)
                # A bounded scrolled viewport can hide the first-row prompt.
                start = max(0, y - 7)
                visible_rows = lines[start:y + 1]
                if not visible_rows:
                    return None
                visible_rows[-1] = _take_cells(visible_rows[-1], cursor_x)
                return ''.join(visible_rows)

            def resume(width, height, marker):
                """A real edit after resize draws the frame at the new size.

                The observation is the current editor region at the real cursor,
                not scrollback or pixels reflowed by the client: the typed Q must
                appear there and disappear again with the preserved draft still
                at the real caret. Older rows are not replayed.
                """
                tm('send-keys', '-t', 'owned:0.0', '-l', 'Q')
                wait(lambda: (composer(width, height) or '').endswith(marker + 'Q'), f'fresh {width}x{height} editor did not echo the typed cell at the caret')
                typed_y, _ = caret()
                tm('send-keys', '-t', 'owned:0.0', 'BSpace')

                def restored():
                    text = composer(width, height)
                    return text is not None and text.endswith(marker) and 'Q' not in text

                wait(restored, f'fresh {width}x{height} frame after BSpace lost the draft')
                return typed_y

            def grow_editor(marker, *, clear_history=False):
                if clear_history:
                    # Only this owned pane's native scrollback, after selection
                    # was checked. Leave its live cells and the Thin draft alone.
                    tm('clear-history', '-t', 'owned:0.0')
                    assert tm('display-message', '-p', '-t', 'owned:0.0', '#{history_size}').strip() == '0'
                passive_resize(100, 40)
                # tmux has now reflowed/backfilled the window. The fresh frame
                # advances from this caret. Both long drafts follow a transcript,
                # so their eight editor rows have a separator and status above.
                # The initial plain editor has only its startup hint.
                origin_y, _ = caret()
                advance = (2 + 8) if wrap else (1 + 1)
                if clear_history:
                    assert origin_y + advance < 39, 'no-history control lacks room below the fresh editor'
                typed_y = resume(100, 40, marker)
                restored_y, _ = caret()
                expected_y = min(origin_y + advance, 39)
                assert typed_y == restored_y == expected_y, (
                    f'fresh edit did not follow the reflowed caret: origin={origin_y}, '
                    f'expected={expected_y}, Q={typed_y}, BSpace={restored_y}')
                print(f'PASS reflow caret: origin={origin_y}, Q=BSpace={typed_y}, advance={advance}')

            _check_editor_helper()
            try:
                wait(lambda: (root / 'sock').exists(), 'owned emulator startup timed out')
                if table_width:
                    pipe_table_pty.check(tm, wait, httpd, project, app)
                    assert OwnedService.requests == 0 and OwnedService.failed is None, 'unexpected table HTTP'
                    return
                tm('new-session', '-d', '-s', 'owned', '-x', '80', '-y', '24', '-c', str(project), shlex.quote(app))
                wait(lambda: visible(80, 24), 'initial composer frame not visible at 80x24')
                if shrink_bottom is not None:
                    OwnedService.allow_history_seed = True
                    check_composer_shrink(tm, wait, caret, lines_now, composer, shrink_bottom)
                    assert OwnedService.requests == 1 and OwnedService.failed is None, 'unexpected shrink HTTP'
                    return
                initial_y, _ = caret()
                assert initial_y < 23, 'initial composer was forced to the physical bottom'
                assert all(not line.strip() for line in lines_now()[initial_y + 1:]), 'unexpected cells below initial composer'
                tm('send-keys', '-t', 'owned:0.0', '-l', 'long-viewport-draft-abcdefghijklmnopqrstuvwxyz-世界-END')
                wait(lambda: visible(80, 24, '世界-END', True), 'wide-character draft missing')
                if wrap:
                    history_seed = '!true' if local_command else 'wrap-history-seed'
                    if not local_command:
                        # The ordinary wrap mode uses one owned loopback reply.
                        OwnedService.allow_history_seed = True
                    tm('send-keys', '-t', 'owned:0.0', 'C-u')
                    tm('send-keys', '-t', 'owned:0.0', '-l', history_seed)
                    tm('send-keys', '-t', 'owned:0.0', 'Enter')

                    def history_ready():
                        if not visible(80, 24):
                            return False
                        # A completed command row may legitimately move into
                        # native scrollback while the fresh composer stays on the
                        # live cursor row. Completion is not synonymous with
                        # retaining that row in the current grid.
                        transcript = tm('capture-pane', '-p', '-S', '-200', '-t', 'owned:0.0').splitlines()
                        if local_command:
                            return any('bash true' in ' '.join(line.split()) for line in transcript)
                        return any('wrap-history-ready' in line for line in transcript)

                    wait(history_ready, 'owned history seed did not complete')
                    assert OwnedService.failed is None
                    if not local_command:
                        check_native_selection(tm)
                        print('PASS native-selection: tmux soft-wrapped body, hard breaks and exact code indentation')
                    value = 'wrap-A-' + 'abcdefghij' * 20 + '-WRAP-END'
                    tm('send-keys', '-t', 'owned:0.0', 'C-u')
                    tm('send-keys', '-t', 'owned:0.0', '-l', value)
                    wait(lambda: visible(80, 24, '-WRAP-END', True), 'wrapped input end missing')
                    lines = lines_now()
                    prompt_rows = [i for i, line in enumerate(lines) if _has_prefix(line)]
                    assert not prompt_rows or prompt_rows[0] < caret()[0], 'long input did not wrap'
                    ended = caret()
                    tm('send-keys', '-t', 'owned:0.0', 'Up')
                    wait(lambda: caret() == (ended[0] - 1, ended[1]), 'Up did not move to the previous visual input row')
                    tm('send-keys', '-t', 'owned:0.0', 'Down')
                    wait(lambda: caret() == ended, 'Down did not restore the visual input row/column')
                    after_arrows = lines_now()
                    assert sum(_has_prefix(line) for line in after_arrows) <= 1, 'visual arrows duplicated the composer'
                    draft_row = caret()[0]
                    assert (composer(80, 24) or '').endswith('-WRAP-END'), 'visual arrows replaced or clipped the draft'

                    def at_start(decoration, text=''):
                        y, x = caret()
                        lines = lines_now()
                        if y >= len(lines):
                            return False
                        actual = with_context(decoration, lines[y])
                        return (x == sum(map(_cell_width, actual))
                                and lines[y].startswith(actual + text)
                                and sum(_has_prefix(line, decoration) for line in lines) == 1)

                    tm('send-keys', '-t', 'owned:0.0', 'Home')
                    wait(lambda: at_start(IDLE_PREFIX), 'wrapped input Home caret misplaced')
                    tm('send-keys', '-t', 'owned:0.0', 'Up')
                    # Recalling a local `!command` switches the composer to command
                    # mode; the visible marker isn't part of the editor text.
                    recalled_marker = prefix(marker='!') if local_command else IDLE_PREFIX
                    recalled_text = 'true' if local_command else history_seed
                    wait(lambda: at_start(recalled_marker, recalled_text), 'origin Up did not recall the submitted input')
                    tm('send-keys', '-t', 'owned:0.0', 'Down')
                    wait(lambda: at_start(IDLE_PREFIX, 'wrap-A-'), 'origin Down did not restore the original multiline draft')
                    start = caret()
                    tm('send-keys', '-t', 'owned:0.0', 'Right')
                    start_right = (start[0], start[1] + 1)
                    wait(lambda: caret() == start_right, 'Right did not leave the exact input origin')
                    tm('send-keys', '-t', 'owned:0.0', 'Up')
                    wait(lambda: caret() == start_right, 'top visual row at nonzero column entered history')
                    tm('send-keys', '-t', 'owned:0.0', '-l', 'X')
                    tm('send-keys', '-t', 'owned:0.0', 'End')
                    wait(lambda: visible(80, 24, '-WRAP-END', True), 'redraw from middle cursor corrupted tail')
                    tm('send-keys', '-t', 'owned:0.0', 'C-u')
                    tm('send-keys', '-t', 'owned:0.0', '-l', 'large-' + '世界🙂abcdefghij' * 100 + '-UNICODE-END')
                    wait(lambda: visible(80, 24, '-UNICODE-END', True), 'bounded Unicode viewport end missing')
                    lines = lines_now()
                    prompt_rows = [i for i, line in enumerate(lines) if _has_prefix(line)]
                    # Eight rendered composer rows, measured from the real cursor
                    # row instead of an assumed physical bottom. A long scrolled
                    # viewport may hide the first-row prompt entirely.
                    if prompt_rows:
                        assert 0 <= caret()[0] - prompt_rows[0] <= 7, 'composer exceeded eight-row viewport'
                    tm('send-keys', '-t', 'owned:0.0', 'Home')
                    wait(lambda: at_start(IDLE_PREFIX), 'bounded viewport did not follow Home')
                    tm('send-keys', '-t', 'owned:0.0', 'End')
                    wait(lambda: visible(80, 24, '-UNICODE-END', True), 'bounded viewport did not follow End')
                    print(f'PASS composer-wrap: seed={"local-command" if local_command else "loopback"}, visible multiline input, visual rows, exact-origin history/draft restore, bounded Unicode viewport')
                # Passive resize stage: the client owns reflow of already displayed
                # cells. Thin takes the new dimensions, drops old-frame authority
                # and resumes on real input; no automatic repair or application
                # reflow of older rows is required. Fresh frames follow the caret.
                marker = '-UNICODE-END' if wrap else '世界-END'
                for width, height in ((80, 40), (80, 8), (80, 24), (40, 24), (80, 24)):
                    passive_resize(width, height)
                passive_resize(40, 8)
                resume(40, 8, marker)
                grow_editor(marker)
                if wrap and not local_command:
                    # Repeat the same grow with guaranteed headroom: a true
                    # bottom anchor must still fail even if native history made
                    # reaching the last row legitimate in the preceding grow.
                    passive_resize(40, 8)
                    resume(40, 8, marker)
                    grow_editor(marker, clear_history=True)
                passive_resize(80, 24)
                resume(80, 24, marker)
                expected_requests = 1 if wrap and not local_command else 0
                assert OwnedService.requests == expected_requests, 'unexpected resize/draft/helper HTTP'
                assert OwnedService.failed is None, f'owned loopback assertion failed: {OwnedService.failed}'
                assert cfg.read_text() == json.dumps(config), 'resize changed settings'
                tm('send-keys', '-t', 'owned:0.0', 'C-u')

                def empty_prompt(width=80, height=24):
                    state = pane_state(width, height)
                    if state is None:
                        return False
                    y, x, flag, dead = state
                    lines = lines_now()
                    return (flag == 1 and not dead and 0 <= y < len(lines) and
                            empty_at(lines[y], x, prefix(width)))

                wait(empty_prompt, 'draft did not clear at the idle caret')
                if not wrap:
                    # A terminal tab can briefly have a different size without
                    # rewrapping any of the live input. Check the whole pane,
                    # since a correct caret alone misses the abandoned prompt.
                    held = 'tab-switch-draft'
                    tm('send-keys', '-t', 'owned:0.0', '-l', held)
                    wait(lambda: composer(80, 24) == held, 'draft not at caret before tab switch')
                    passive_resize(78, 23)
                    passive_resize(80, 24)
                    resume(80, 24, held)
                    assert sum(row.count(held) for row in lines_now()) == 1, 'tab switch left a duplicate draft'
                    tm('send-keys', '-t', 'owned:0.0', 'C-u')
                    wait(empty_prompt, 'draft did not clear after tab switch')
                    assert all(held not in row for row in lines_now()), 'stale draft after clearing input'
                if wrap and not local_command:
                    tm('send-keys', '-t', 'owned:0.0', '-l', PREVIEW_PROMPT)
                    tm('send-keys', '-t', 'owned:0.0', 'Enter')

                    def joined_rows(*args):
                        # -J retains the terminal's right padding. Strip it only
                        # after joining; never trim inside a wrapped answer.
                        return [row.rstrip(' ') for row in tm('capture-pane', '-p', '-J', *args, '-t', 'owned:0.0').splitlines()]

                    def answer_rows(rows):
                        # Exclude the preceding wrap fixture, count even a stale
                        # delimiter-only row or a fragment of this short answer.
                        return [row for row in rows if any(ch in row for ch in '`可以直接使用。')]

                    for index, ((_, _, expected), gate) in enumerate(zip(PREVIEW_STAGES, httpd.preview_gates)):
                        def stage_visible():
                            pane = joined_rows()
                            if index == 0:
                                return expected in pane
                            return PREVIEW_PROMPT in pane and answer_rows(pane[pane.index(PREVIEW_PROMPT) + 1:]) == [expected]

                        wait(stage_visible, f'Unicode preview stage {index} missing before next SSE delta')
                        gate.set()
                    wait(empty_prompt, 'preview did not settle at the idle caret')
                    transcript = joined_rows('-S', '-200')
                    assert PREVIEW_PROMPT in transcript, 'preview turn absent from native transcript'
                    turn = transcript[transcript.index(PREVIEW_PROMPT) + 1:]
                    assert answer_rows(turn) == [PREVIEW_BODY + '。'], 'committed preview left stale or duplicate cells'
                    assert '正在推敲。' not in turn and OwnedService.requests == 2 and OwnedService.failed is None
                    print('PASS inline-preview: gated reasoning, literal increments, resolved span and exact final row')

                    # An ordered helper completion is not a visible update while
                    # this nonempty draft hides suggestions. Release only after
                    # a real edit at the old size and a full quiet resize at the
                    # new one; observe the pane from *before* the response.
                    assert httpd.suggestion_arrived.wait(3), 'preview suggestion never arrived'
                    held = 'hidden-suggestion-draft'
                    tm('send-keys', '-t', 'owned:0.0', '-l', held)
                    wait(lambda: composer(80, 24) == held, 'hidden-suggestion draft not at caret')
                    passive_resize(100, 40)
                    before = (lines_now(), caret())
                    httpd.release_suggestion.set()
                    assert httpd.suggestion_replied.wait(1), 'preview suggestion did not reply'
                    assert quiet() and (lines_now(), caret()) == before, 'hidden suggestion repainted the resize-waiting editor'
                    resume(100, 40, held)
                    tm('send-keys', '-t', 'owned:0.0', 'C-u')
                    # tmux strips trailing spaces on an empty row. Check the
                    # actual cursor cell instead of parsing nonexistent padding.
                    wait(lambda: empty_prompt(100, 40), 'hidden-suggestion draft did not clear')
                    assert OwnedService.requests == 2 and OwnedService.failed is None
                tm('send-keys', '-t', 'owned:0.0', 'C-d')

                def exited_cleanly():
                    dead, status, signal, pid = tm('display-message', '-p', '-t', 'owned:0.0', '#{pane_dead}|#{pane_dead_status}|#{pane_dead_signal}|#{pane_pid}').strip().split('|')
                    if dead != '1' or signal not in ('', '0'):
                        return False
                    if status == '0':
                        return True
                    # Some tmux versions leave pane_dead_status empty while the
                    # owned direct child is still an unreaped zombie. Linux
                    # /proc stat field 52 is the raw wait status; zero proves a
                    # normal exit without changing the child topology/timing.
                    try:
                        fields = (Path('/proc') / pid / 'stat').read_text().rsplit(') ', 1)[1].split()
                        return len(fields) >= 50 and int(fields[49]) == 0
                    except (FileNotFoundError, ValueError, IndexError):
                        return False

                wait(exited_cleanly, 'application did not exit cleanly')
                print(f'PASS resize-viewport: passive height/width/ABA without repaint, fresh frame at new dimensions on real input, draft retained, cursor visible, HTTP={OwnedService.requests}, clean exit')
            finally:
                if server.poll() is None:
                    subprocess.run(base + ['kill-server'], env=env, timeout=3, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                    try:
                        server.wait(timeout=3)
                    except subprocess.TimeoutExpired:
                        server.kill()
                        server.wait(timeout=3)
    finally:
        httpd.release_suggestion.set()
        for gate in httpd.preview_gates + httpd.table_gates:
            gate.set()
        httpd.shutdown()
        httpd.server_close()
        thread.join(timeout=2)


if __name__ == '__main__':
    try:
        assert len(sys.argv) in (2, 3) and (len(sys.argv) == 2 or sys.argv[2] in ('--wrap', '--local-command', '--pipe-table', '--composer-shrink'))
        mode = sys.argv[2] if len(sys.argv) == 3 else None
        app = str(Path(sys.argv[1]).resolve())
        if mode in ('--wrap', '--composer-shrink'):
            for bottom in (False, True):
                run(app, shrink_bottom=bottom)
        if mode not in ('--pipe-table', '--composer-shrink'):
            run(app, wrap=mode is not None, local_command=mode == '--local-command')
        if mode in ('--wrap', '--pipe-table'):
            for width in (80, 12):
                run(app, table_width=width)
    except Exception as exc:
        # No config/screen/HTTP body diagnostics, only bounded fixture messages.
        print(f'FAIL resize-viewport: {type(exc).__name__}: {exc}', file=sys.stderr)
        sys.exit(1)
