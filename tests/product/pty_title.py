"""The one OSC emitted by Thin's PTY UI: ESC ] 2 ; UTF-8 title BEL."""
import re

from composer_fixture import SPINNERS


def title_basename(title):
    """The composer shows the project name without the window's activity marker."""
    if len(title) >= 3 and title[0] in SPINNERS and title[1] == ' ':
        return title[2:]
    return title


def title_end(data, i):
    """Return the offset after BEL, or None to retain an incomplete title."""
    prefix = b'\x1b]2;'
    # Resize/exit can cancel an incomplete title before or within its payload.
    cancel = data.find(b'\x18', i + 2, i + len(prefix) + 256)
    if cancel >= 0 and b'\x07' not in data[i:cancel]:
        fragment = data[i:cancel]
        assert prefix.startswith(fragment) or (fragment.startswith(prefix) and not re.search(rb'[\x00-\x1f\x7f]', fragment[len(prefix):]))
        return cancel + 1
    assert prefix.startswith(data[i:i + len(prefix)]), 'unsupported OSC'
    start = i + len(prefix)
    if start > len(data):
        return None
    # A product title is at most 255 bytes. Never buffer unrelated output
    # indefinitely while waiting for a missing BEL.
    end = data.find(b'\x07', start, start + 256)
    stop = len(data) if end < 0 else end
    assert stop - start <= 255, 'unterminated or oversized OSC title'
    payload = data[start:stop]
    assert not re.search(rb'[\x00-\x1f\x7f]', payload), 'control in OSC title'
    if end < 0:
        return None  # The last read may even split a UTF-8 scalar.
    title = payload.decode('utf-8')
    assert title and not any('\x80' <= ch <= '\x9f' for ch in title), 'invalid OSC title'
    return end + 1


def assert_title_contract(screen_type):
    sequence = b'\x1b]2;' + '项目'.encode() + b'\x07'
    for split in range(len(sequence) + 1):
        screen = screen_type(8)
        screen.feed(b'A' + sequence[:split])
        assert ''.join(screen.grid[0]) == 'A       ' and (screen.row, screen.col) == (0, 1)
        screen.feed(sequence[split:] + b'B')
        assert ''.join(screen.grid[0]) == 'AB      ' and (screen.row, screen.col) == (0, 2)
        assert not screen.pending
        if 2 <= split < len(sequence):
            screen = screen_type(8)
            screen.feed(sequence[:split]); screen.feed(b'\x18C')
            assert ''.join(screen.grid[0]) == 'C       '
    for suffix in (b'0;other\x07', b'52;other\x07', b'2;title\x1b\\', b'2;x\ny\x07', b'2;\xc2\x9c\x07'):
        screen = screen_type(8)
        screen.feed(b'\x1b]')
        try:
            screen.feed(suffix)
        except AssertionError:
            continue
        raise AssertionError('accepted unsupported OSC')
