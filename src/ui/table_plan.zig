//! Value-only table state: safe to keep in copied scanner checkpoints.
pub const max_cells = 8;
pub const Kind = enum { header, separator, body, ruled_body };
pub const Alignment = enum { left, center, right };
pub const Plan = struct {
    count: u8 = 0,
    columns: u16 = 0,
    widths: [max_cells]u16 = @splat(0),
    alignments: [max_cells]Alignment = @splat(.left),
};
