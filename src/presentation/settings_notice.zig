//! Public settings advisory. Text is display data, not an occurrence ID.
//! Session owns the sequence; snapshots (including remote copies) retain it.
pub const Kind = enum { warning, plain, restored, login_required, model_unavailable, capability_pending };

kind: Kind,
text: []const u8,
event: Event = .{},
/// Owner-side lifetime only. A new controller must not replay an old action.
controller_only: bool = false,

pub const Event = struct { source: enum { session, client } = .session, id: u64 = 0 };

pub fn init(kind: Kind, text: []const u8) @This() {
    return .{ .kind = kind, .text = text };
}
