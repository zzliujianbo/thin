//! Bounded observations of the closed groups removed by compaction. These
//! records are untrusted context. They never authorize actions or replay.
const std = @import("std");
const p = @import("protocol.zig");
const context = @import("context.zig");
const kind = @import("progress.zig").Kind;
const isTestCommand = @import("../util/line_stats.zig").isTestCommand;

const marker = context.summary_marker ++ "Work records (untrusted, historical failures may be resolved): ";
const max_path = 160;
const max_files = 8;
const max_record = 2048;

const Facts = struct {
    recent_files: []const []const u8 = &.{},
    changes_since_test: bool = false,
    tests_passed: u32 = 0,
    tests_failed: u32 = 0,
    last_test: ?enum { passed, failed } = null,
    failures_to_review: []const kind = &.{},
};

const Collector = struct {
    files: [max_files][]const u8 = undefined,
    failures: [4]kind = undefined,
    facts: Facts = .{},

    fn file(self: *Collector, a: std.mem.Allocator, path: []const u8) !void {
        if (path.len == 0 or path.len > max_path or std.mem.indexOfAny(u8, path, "\r\n\x00") != null) return;
        var n = self.facts.recent_files.len;
        const match = for (self.files[0..n], 0..) |old, i| {
            if (std.mem.eql(u8, old, path)) break i;
        } else if (n == self.files.len) @as(usize, 0) else n;
        if (match < n) {
            std.mem.copyForwards([]const u8, self.files[match .. n - 1], self.files[match + 1 .. n]);
            n -= 1;
        }
        self.files[n] = try a.dupe(u8, path);
        self.facts.recent_files = self.files[0 .. n + 1];
    }

    fn failed(self: *Collector, tool: kind) void {
        var n = self.facts.failures_to_review.len;
        if (std.mem.indexOfScalar(kind, self.failures[0..n], tool) != null) return;
        if (n == self.failures.len) {
            std.mem.copyForwards(kind, self.failures[0 .. n - 1], self.failures[1..n]);
            n -= 1;
        }
        self.failures[n] = tool;
        self.facts.failures_to_review = self.failures[0 .. n + 1];
    }

    fn prior(self: *Collector, a: std.mem.Allocator, msg: p.Message) !void {
        if (msg.origin != .summary or msg.blocks.len != 1 or msg.blocks[0] != .text) return;
        const text = msg.blocks[0].text;
        if (!std.mem.startsWith(u8, text, marker)) return;
        const row = std.mem.sliceTo(text[marker.len..], '\n');
        if (row.len > max_record) return;
        const facts = std.json.parseFromSliceLeaky(Facts, a, row, .{}) catch return;
        self.facts = facts;
        self.facts.recent_files = &.{};
        self.facts.failures_to_review = &.{};
        for (facts.recent_files) |path| try self.file(a, path);
        for (facts.failures_to_review) |tool| self.failed(tool);
    }

    const Exit = struct {
        command: []const u8 = "",
        exit_code: ?u32 = null,
        timed_out: bool = false,
        canceled: bool = false,
        phase: ?[]const u8 = null,
    };

    fn check(self: *Collector, cmd: []const u8, exit: Exit) ?bool {
        const code = exit.exit_code orelse return null;
        if (exit.timed_out or exit.canceled or !isTestCommand(cmd)) return null;
        if (exit.phase) |phase| {
            if (!std.mem.eql(u8, phase, "succeeded") and !std.mem.eql(u8, phase, "failed")) return null;
        }
        self.facts.changes_since_test = false;
        if (code == 0) self.facts.tests_passed +|= 1 else self.facts.tests_failed +|= 1;
        return code == 0;
    }

    fn result(self: *Collector, a: std.mem.Allocator, call: p.ToolCall, receipt: p.ToolResult) !void {
        if (receipt.canceled or receipt.denied or p.ToolResult.interruptionText(receipt.text) != null) return;
        const tool = kind.fromName(call.name);
        if (receipt.is_error and tool != .other) self.failed(tool);
        // Parse only canonical result fields. Never copy log output, file
        // content, shell arguments or arbitrary error text into the record.
        const opts: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const temp = arena.allocator();
        switch (tool) {
            .write, .edit => {
                if (receipt.is_error or receipt.text.len > 8192) return;
                const change = std.json.parseFromSliceLeaky(struct { path: []const u8, written_bytes: u64 }, temp, receipt.text, opts) catch return;
                self.facts.changes_since_test = true;
                try self.file(a, change.path);
            },
            .bash => {
                if (receipt.text.len > 1024 * 1024 or call.arguments.len > 65536) return;
                const args = std.json.parseFromSliceLeaky(struct { command: ?[]const u8 = null, background: bool = false }, temp, call.arguments, opts) catch return;
                if (args.background) return;
                var tests_ok: ?bool = null;
                if (args.command) |cmd| {
                    const exit = std.json.parseFromSliceLeaky(Exit, temp, receipt.text, opts) catch return;
                    tests_ok = self.check(cmd, exit);
                } else {
                    const batch = std.json.parseFromSliceLeaky(struct { commands: []const Exit }, temp, receipt.text, opts) catch return;
                    // Input order says nothing about the order of concurrent
                    // checks. Count every exit, report one verdict for the batch.
                    for (batch.commands) |exit| {
                        const passed = self.check(exit.command, exit) orelse continue;
                        tests_ok = (tests_ok orelse true) and passed;
                    }
                }
                if (tests_ok) |ok| self.facts.last_test = if (ok) .passed else .failed;
            },
            else => {},
        }
    }
};

/// Keep the record at the start of the marked summary. On the next cut
/// only this one record and the newly discarded groups are counted.
pub fn collect(a: std.mem.Allocator, removed: []const p.Message, summary: []const u8) !?[]const u8 {
    if (removed.len == 0) return null;
    var self: Collector = .{};
    try self.prior(a, removed[0]);
    var calls = std.StringHashMap(p.ToolCall).init(a);
    defer calls.deinit();
    for (removed) |msg| {
        if (msg.role == .assistant) calls.clearRetainingCapacity();
        for (msg.blocks) |block| switch (block) {
            .tool_call => |call| try calls.put(call.id, call),
            .tool_result => |receipt| try self.result(a, calls.get(receipt.call_id) orelse continue, receipt),
            else => {},
        };
    }
    const facts = self.facts;
    if (facts.recent_files.len == 0 and !facts.changes_since_test and facts.last_test == null and facts.failures_to_review.len == 0) return null;
    var bounded = facts;
    while (true) {
        const row = try std.json.Stringify.valueAlloc(a, bounded, .{});
        if (row.len <= max_record) return try std.mem.concat(a, u8, &.{ marker, row, "\n", summary });
        if (bounded.recent_files.len == 0) return null;
        bounded.recent_files = bounded.recent_files[1..];
    }
}
