"""Visible composer text for owned PTYs (no ANSI or history matching)."""

SPINNERS = '⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏'


def prefix(columns=80, basename='project', *, label='fixture-model', badge='—', marker=''):
    """Literal golden prefixes at the geometries used by these fixtures."""
    assert marker in ('', '!', *SPINNERS)
    mark = marker or '>'
    if columns == 12:  # Eight available one-cell positions including editor separator.
        return f'({badge}){mark} ' if badge != '—' and len(badge) <= 4 else f'{mark} '
    if columns in (24, 40):
        assert (basename, label, badge) == ('project', 'fixture-model', '—')
        if columns == 24:
            label, basename = 'f...', '...'
        else:
            label = 'fixture...'
    return f'({badge}) {label}@ {basename} {mark} '


def empty_at(row, column, decoration):
    # PTY grids include terminal padding; tmux capture-pane may omit it. The
    # actual caret, not rstrip() or a run of spaces, locates the editor origin.
    # All live model/project/badge glyphs in these fixtures are one cell each.
    return column == len(decoration) and row.rstrip(' ') == decoration.rstrip(' ')
