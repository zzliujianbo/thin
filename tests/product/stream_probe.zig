//! Dedicated root for the owned K0000..K1599 stream fixture. No stream
//! contents, paths or account information are stored in the trace.
const std = @import("std");
const app = @import("thin_app");

pub const stream_probe = struct {
    const Times = [1600]u64;
    const Trace = struct {
        parsed: Times = @splat(0),
        owner: Times = @splat(0),
        queued: Times = @splat(0),
        received: Times = @splat(0),
        applied: Times = @splat(0),
        draw: Times = @splat(0),
        ready: Times = @splat(0),
        write: Times = @splat(0),
    };
    // Each stage has one writer in this single-request fixture. Only read
    // the combined arrays after the application has joined its workers.
    var trace: Trace = .{};
    var draw: u64 = 0;
    var ready: u64 = 0;
    var write: u64 = 0;
    var covered: usize = 0;
    var frame_count: usize = 0;

    fn now() u64 {
        var ts: std.c.timespec = undefined;
        if (std.c.clock_gettime(.MONOTONIC, &ts) != 0) return 0;
        return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
    }

    pub fn beginDraw() void {
        draw = now();
    }
    pub fn endDraw(ui: anytype) void {
        ready = now();
        frame_count = 0;
        const draft = ui.draft orelse return;
        // Use the same source coverage as delivery ACKs. Diff writes and
        // wrapped rows need not contain the entire five-byte marker.
        for (ui.frame_records) |record| {
            if (record.record_id != ui.records.items[draft].id) continue;
            frame_count = @min(trace.write.len, (record.visible_source_end + 1) / "K0000 ".len);
            break;
        }
    }

    pub fn beginWrite() void {
        write = now();
    }

    // Date the first successful write of a covering frame at syscall entry.
    // The PTY observer may already be running when the syscall returns.
    pub fn didWrite() void {
        while (covered < frame_count) : (covered += 1) {
            trace.draw[covered] = draw;
            trace.ready[covered] = ready;
            trace.write[covered] = write;
        }
    }

    pub fn mark(comptime stage: std.meta.FieldEnum(Trace), data: []const u8) void {
        const at = now();
        var rest = data;
        while (std.mem.findScalar(u8, rest, 'K')) |k| {
            rest = rest[k + 1 ..];
            if (rest.len < 4) break;
            var index: usize = 0;
            for (rest[0..4]) |ch| {
                if (!std.ascii.isDigit(ch)) break;
                index = index * 10 + (ch - '0');
            } else {
                if (index >= trace.parsed.len) continue;
                const slot = &@field(trace, @tagName(stage))[index];
                if (slot.* == 0) slot.* = at;
            }
        }
    }
};

pub fn main(init: std.process.Init) !u8 {
    const dir = init.environ_map.get("THIN_STREAM_PROBE_DIR") orelse return error.MissingProbeDirectory;
    const a = init.arena.allocator();
    const path = try std.fmt.allocPrint(a, "{s}/stages-{d}.json", .{ dir, std.c.getpid() });
    const result = app.main(init);
    const data = try std.json.Stringify.valueAlloc(a, stream_probe.trace, .{});
    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = path, .data = data, .flags = .{ .exclusive = true } });
    return result;
}
