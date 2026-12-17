"""Visible composer text for owned PTYs (no ANSI or history matching)."""

import re

SPINNERS = '⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏'


def prefix(columns=80, basename='project', *, label='fixture-model', marker=''):
    """Width-one fixture names; keep the terminal's right margin free."""
    assert marker in ('', '!', *SPINNERS)
    mark = marker or '>'
    usable = max(0, columns - 1)
    room = usable - min(24, usable // 3) - 3  # @, one-cell marker, editor space
    context = ':--%' if room >= 26 else ''
    if context:
        room -= len(':100% ')
        if marker:
            context += ' '
    if room < 2 or not label or not basename:
        return f'{mark} '

    def clip(name, cells):
        if len(name) <= cells:
            return name
        dots = '.' * min(3, cells)
        return name[:cells - len(dots)] + dots

    folder = clip(basename, room // 2)
    return f'{clip(label, room - len(folder))}@{folder}{context}{mark} '


def with_context(decoration, row):
    """Replace only the percentage, keeping the exact marker spacing."""
    suffix = 2 if decoration.endswith('> ') else 3
    field = ':--%'
    if not decoration[:-suffix].endswith(field):
        return decoration
    start = len(decoration) - len(field) - suffix
    match = re.match(r':(?:100|[1-9][0-9]?|0)%', row[start:])
    if match:
        return decoration[:start] + match.group() + decoration[-suffix:]
    return decoration


def empty_at(row, column, decoration):
    # PTY grids include terminal padding; tmux capture-pane may omit it. The
    # actual caret, not rstrip() or a run of spaces, locates the editor origin.
    # All live model/project glyphs in these fixtures are one cell each.
    decoration = with_context(decoration, row)
    return column == len(decoration) and row.rstrip(' ') == decoration.rstrip(' ')
