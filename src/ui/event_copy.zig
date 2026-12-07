//! One aligned allocation owns both the block array and every variable-length
//! field of a queued UI event. Item lifetimes and delivery metadata stay with
//! the bridge/client; this copy never removes a canonical block.
const std = @import("std");
const p = @import("../core/protocol.zig");
const r = @import("../core/runtime.zig");
const Field = @import("../core/tool_preview.zig").Field;

pub const Storage = []align(@alignOf(p.Block)) u8;
pub const Policy = union(enum) {
    /// Trusted producer: omit denied bodies; bound non-local results by bytes.
    presentation: usize,
    /// Own the supplied result verbatim (it is already a display projection).
    transport,
};

const Owned = struct { event: r.Event, storage: Storage, clipped: bool };

pub fn clone(a: std.mem.Allocator, comptime policy: Policy, event: r.Event) !Owned {
    const Pass = Copier(policy);
    var measure = Pass{};
    _ = measure.event(event);
    if (measure.overflow) return error.OutOfMemory;
    const storage = try a.alignedAlloc(u8, .of(p.Block), measure.used);
    var copy = Pass{ .storage = storage };
    const owned = copy.event(event);
    return .{ .event = owned, .storage = storage, .clipped = copy.clipped };
}

fn Copier(comptime policy: Policy) type {
    return struct {
        const Self = @This();
        storage: ?Storage = null,
        used: usize = 0,
        overflow: bool = false,
        clipped: bool = false,

        fn text(self: *Self, src: []const u8) []const u8 {
            const start = self.used;
            self.used = std.math.add(usize, start, src.len) catch {
                self.overflow = true;
                return "";
            };
            const buf = self.storage orelse return "";
            const dest = buf[start..self.used];
            @memcpy(dest, src);
            return dest;
        }

        fn resultText(self: *Self, src: []const u8, denied: bool, local: bool) []const u8 {
            switch (policy) {
                .presentation => |limit| {
                    if (denied) return "";
                    if (!local and src.len > limit) {
                        var n = limit;
                        while (n > 0 and (src[n] & 0xc0) == 0x80) n -= 1;
                        self.clipped = true;
                        return self.text(src[0..n]);
                    }
                },
                .transport => {},
            }
            return self.text(src);
        }

        fn field(self: *Self, src: ?Field) ?Field {
            const value = src orelse return null;
            return .{ .text = self.text(value.text), .truncated = value.truncated };
        }

        fn block(self: *Self, b: p.Block) p.Block {
            return switch (b) {
                .text => |s| .{ .text = self.text(s) },
                .reasoning => |s| .{ .reasoning = self.text(s) },
                .tool_call => |c| .{ .tool_call = .{ .id = self.text(c.id), .name = self.text(c.name), .arguments = self.text(c.arguments), .item_id = if (c.item_id) |s| self.text(s) else null } },
                .tool_result => |v| blk: {
                    var c = v;
                    c.call_id = self.text(v.call_id);
                    c.text = self.resultText(v.text, v.denied, false);
                    break :blk .{ .tool_result = c };
                },
            };
        }

        fn blocks(self: *Self, src: []const p.Block) []const p.Block {
            // Reserve the aligned array first; all nested strings follow it.
            self.used = std.math.mul(usize, src.len, @sizeOf(p.Block)) catch {
                self.overflow = true;
                return &.{};
            };
            const dst: []p.Block = if (self.storage) |buf| @as([*]p.Block, @ptrCast(buf.ptr))[0..src.len] else &.{};
            for (src, 0..) |b, i| {
                const cloned = self.block(b);
                if (self.storage != null) dst[i] = cloned;
            }
            return dst;
        }

        fn event(self: *Self, e: r.Event) r.Event {
            return switch (e) {
                .text => |s| .{ .text = self.text(s) },
                .reasoning => |s| .{ .reasoning = self.text(s) },
                .user_committed => |v| .{ .user_committed = .{ .id = v.id, .text = self.text(v.text) } },
                .assistant_committed => |b| .{ .assistant_committed = self.blocks(b) },
                .tool_preview => |v| .{ .tool_preview = .{ .index = v.index, .arguments = self.text(v.arguments), .write_file = v.write_file, .argument_bytes = v.argument_bytes } },
                .tool_view => |v| blk: {
                    var c = v;
                    c.name = self.text(v.name);
                    c.fields.path = self.field(v.fields.path);
                    c.fields.command = self.field(v.fields.command);
                    c.fields.action = self.field(v.fields.action);
                    c.fields.topic = self.field(v.fields.topic);
                    break :blk .{ .tool_view = c };
                },
                // Only authorize() receives the producer's process-local Inbox.
                .permission => |v| .{ .permission = .{ .id = v.id, .tool_name = self.text(v.tool_name), .description = self.text(v.description), .interrupt = null } },
                .batch_progress => |v| blk: {
                    // Both paths own a display caption, not the raw command.
                    var c = v;
                    const caption = @import("../util/batch_display.zig").caption(v.command);
                    c.command = self.text(caption.command.slice());
                    self.clipped = caption.clipped;
                    break :blk .{ .batch_progress = c };
                },
                .tool_started => |v| blk: {
                    var c = v;
                    c.name = self.text(v.name);
                    break :blk .{ .tool_started = c };
                },
                .tool_result => |v| blk: {
                    var c = v;
                    c.name = self.text(v.name);
                    c.result.text = self.resultText(v.result.text, v.result.denied, v.local);
                    break :blk .{ .tool_result = c };
                },
                .compaction_failed => |v| .{ .compaction_failed = .{ .err = v.err, .name = self.text(v.name) } },
                .state, .context_snapshot, .permission_cleared, .tool_views, .usage, .retry_progress, .fallback, .compacted, .compaction_skipped, .background_completed, .finished => e,
            };
        }
    };
}
