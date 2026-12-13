//! Local, scrollable project memory. Neither queries nor topic contents are
//! submitted as messages. Management can rebuild the cache but never edits facts.
const std = @import("std");
const fs = @import("../platform/filesystem.zig");
const mem = @import("../tools/memory.zig");
const indexer = @import("../tools/memory_index.zig");
const knowledge = @import("../tools/knowledge_store.zig");
const Report = @import("../core/memory_recall.zig").Report;
const Allocator = std.mem.Allocator;

pub const actions = [_][]const u8{ "browse", "search", "recent", "recall", "maintenance", "rebuild" };
pub const first_row = 2;
const captions = [_][]const u8{ "Browse topics", "Search project memory", "Recent changes", "Last recall", "Maintenance", "Rebuild index" };

fn age(a: Allocator, now: i64, ms: i64) ![]const u8 {
    if (ms == 0) return "never";
    const minutes = @divTrunc(@max(0, now -| ms), std.time.ms_per_min);
    if (minutes < 1) return "just now";
    if (minutes < 60) return std.fmt.allocPrint(a, "{d}m ago", .{minutes});
    if (minutes < 1440) return std.fmt.allocPrint(a, "{d}h ago", .{@divTrunc(minutes, 60)});
    return std.fmt.allocPrint(a, "{d}d ago", .{@divTrunc(minutes, 1440)});
}

fn newer(_: void, left: indexer.Doc, right: indexer.Doc) bool {
    if (left.updated_ms != right.updated_ms) return left.updated_ms > right.updated_ms;
    return std.mem.order(u8, left.key, right.key) == .lt;
}

fn row(w: *std.Io.Writer, a: Allocator, index: indexer.Index, doc: indexer.Doc) !void {
    try w.print("\n{s}.md  ·  {s}  ·  {s}{s}", .{ doc.key, @tagName(doc.kind), try age(a, index.now, doc.updated_ms), if (doc.stale(index.now)) "  ·  review" else "" });
}

pub fn details(a: Allocator, io: std.Io, project: ?[]const u8, report: Report, argument: []const u8) ![]u8 {
    var out = std.Io.Writer.Allocating.init(a);
    defer out.deinit();
    const w = &out.writer;
    var parts = std.mem.tokenizeAny(u8, argument, " \t");
    const op = parts.next() orelse "";
    const rest = std.mem.trim(u8, parts.rest(), " \t");
    if (std.mem.eql(u8, op, "recall")) {
        if (report.generation == 0) return a.dupe(u8, "No recall in this session yet.");
        if (report.unavailable) return a.dupe(u8, "Memory was unavailable for the last task.");
        try w.print("Last recall  ·  {d} topics  ·  ~{d} tokens  ·  {d} ms", .{ report.count, report.tokens, report.elapsed_ms });
        var it = std.mem.tokenizeScalar(u8, report.topics(), ' ');
        while (it.next()) |key| try w.print("\n  {s}.md", .{key});
        return out.toOwnedSlice();
    }
    const search = std.mem.eql(u8, op, "search");
    const read = std.mem.eql(u8, op, "read");
    if ((search or read) != (rest.len != 0)) return a.dupe(u8, "Use /memory search <words> or /memory read <topic>.");
    var root = try fs.Root.open(a, io, project orelse return error.ProjectUnavailable);
    defer root.deinit();
    var store = mem.Store.init(&root);
    store.wait_for_lock = false;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const temp = arena.allocator();
    const rebuilding = std.mem.eql(u8, op, "rebuild");
    const index = try indexer.Index.load(&store, temp, a, rebuilding);
    const stats = index.stats;
    if (op.len == 0 or std.mem.eql(u8, op, "stats")) {
        try w.print("{d} active  ·  {d} legacy  ·  {d} KiB\n{d} duplicates  ·  {d} to review  ·  {d} invalid", .{ stats.active, stats.legacy, stats.bytes / 1024, stats.duplicates, stats.stale, stats.invalid });
        for (captions, 1..) |caption, i| try w.print("\n  {d}  {s}", .{ i, caption });
    } else if (rebuilding) {
        if (!stats.cached and index.docs.len != 0) return error.IndexNotSaved;
        try w.print("Index rebuilt  ·  {d} topics checked\nAll Markdown files were preserved.", .{stats.refreshed});
    } else if (read) {
        const key = if (std.mem.endsWith(u8, rest, ".md")) rest[0 .. rest.len - 3] else rest;
        try mem.validTopic(key);
        for (index.docs) |doc| {
            if (doc.state != .active or !std.mem.eql(u8, key, doc.key)) continue;
            const content = (try store.readVisible(temp, key)).content;
            if (indexer.digest(content) != doc.digest) return error.FileChanged;
            try w.print("{s}.md  ·  {s}\nCreated {s}  ·  Updated {s}  ·  Last recalled {s}\n\n{s}", .{ doc.key, @tagName(doc.kind), try age(temp, index.now, doc.created_ms), try age(temp, index.now, doc.updated_ms), try age(temp, index.now, doc.last_hit_ms), try knowledge.bounded(temp, content, 4096) });
            return out.toOwnedSlice();
        }
        return a.dupe(u8, "No visible topic with that name.");
    } else if (search) {
        const matches = try knowledge.rank(temp, index, rest, false);
        try w.print("{d} matches  ·  /memory read <topic>", .{matches.len});
        for (matches) |hit| try row(w, temp, index, hit.doc.*);
    } else if (std.mem.eql(u8, op, "maintenance")) {
        try w.print("{d} duplicates  ·  {d} to review  ·  {d} invalid\n{d} legacy files excluded. No topics deleted.", .{ stats.duplicates, stats.stale, stats.invalid, stats.legacy });
        var seen: std.AutoHashMapUnmanaged(u64, []const u8) = .empty;
        for (index.docs) |doc| {
            if (doc.state == .legacy) continue;
            if (doc.state == .invalid) {
                try w.print("\nInvalid  {s}.md", .{doc.key});
                continue;
            }
            const known = try seen.getOrPut(temp, doc.digest);
            if (known.found_existing) try w.print("\nDuplicate  {s}.md  =  {s}.md", .{ doc.key, known.value_ptr.* }) else known.value_ptr.* = doc.key;
            if (doc.stale(index.now)) try row(w, temp, index, doc);
        }
    } else if (std.mem.eql(u8, op, "browse") or std.mem.eql(u8, op, "recent")) {
        const recent = std.mem.eql(u8, op, "recent");
        if (recent) std.mem.sort(indexer.Doc, index.docs, {}, newer);
        try w.print("{s}  ·  /memory read <topic>", .{if (recent) "Recent changes" else "Project topics"});
        var shown: usize = 0;
        for (index.docs) |doc| {
            if (doc.state != .active) continue;
            try row(w, temp, index, doc);
            shown += 1;
            if (recent and shown == 20) break;
        }
        if (shown == 0) try w.writeAll("\nNo visible topics.");
    } else try w.writeAll("Use /memory to see available actions.");
    return out.toOwnedSlice();
}
