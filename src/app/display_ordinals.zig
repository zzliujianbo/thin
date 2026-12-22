//! SessionHost-owned, display-only numbering. No call arguments or captions.
const r = @import("../core/runtime.zig");
const p = @import("../core/protocol.zig");
const limit = @import("../core/tool_stream.zig").limit;

pub const Ordinals = struct {
    last: u64 = 0,
    generation: ?u64 = null,
    // Up to one stream window of provisional identities and one window of
    // final-only replacements. A larger canonical batch is still executed:
    // its untracked tail gets numbers as calls start/return, never per delta.
    entries: [2 * limit]struct { index: usize, ordinal: u64 } = undefined,
    len: usize = 0,
    started: ?struct { id: u64, ordinal: u64 } = null,

    fn next(self: *Ordinals) u64 {
        self.last += 1;
        return self.last;
    }

    fn find(self: *const Ordinals, key: ?p.ToolDisplayKey) ?usize {
        const k = key orelse return null;
        if (self.generation != k.generation) return null;
        for (self.entries[0..self.len], 0..) |entry, i| if (entry.index == k.index) return i;
        return null;
    }

    pub fn observe(self: *Ordinals, event: r.Event) ?u64 {
        if (event.panelTool() != null) return null;
        switch (event) {
            .tool_views => |stream| switch (stream.phase) {
                .begin => {
                    self.generation = stream.generation;
                    self.len = 0;
                },
                .discard => if (self.generation == stream.generation) {
                    self.generation = null;
                    self.len = 0;
                },
                .commit => {},
            },
            .tool_view => |v| {
                if (self.find(v.key)) |i| return self.entries[i].ordinal;
                if (!v.ready and v.name.len == 0) return 0; // a withdrawal cannot introduce a call
                const capacity: usize = if (v.ready) self.entries.len else limit;
                if (self.generation != v.key.generation or self.len >= capacity) return 0;
                const n = self.next();
                self.entries[self.len] = .{ .index = v.key.index, .ordinal = n };
                self.len += 1;
                return n;
            },
            .tool_started => |t| {
                const n = if (self.find(t.display_key)) |i| self.entries[i].ordinal else self.next();
                self.started = .{ .id = t.id, .ordinal = n };
                return n;
            },
            .tool_result => |t| {
                const index = self.find(t.display_key);
                const n = if (self.started != null and self.started.?.id == t.id) self.started.?.ordinal else if (index) |i| self.entries[i].ordinal else self.next();
                if (self.started != null and self.started.?.id == t.id) self.started = null;
                if (index) |i| {
                    self.len -= 1;
                    self.entries[i] = self.entries[self.len];
                }
                return n;
            },
            .batch_progress => return null, // child of the already-numbered host call
            .user_committed => return self.last,
            else => {},
        }
        return null;
    }
};
