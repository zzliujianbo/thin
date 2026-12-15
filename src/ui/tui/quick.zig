//! Quick questions have no task, draft, delivery fence or inbox entry.
//! A transient preview and its finished scrollback row share one renderer.
const std = @import("std");
const Ui = @import("../tui.zig").Ui;
const Record = @import("../record.zig").Record;
const quick = @import("../../core/quick.zig");
const remote = @import("../remote_action.zig");

pub const Live = struct {
    record: Record = .{ .kind = .quick },
    start: usize = 0,
    ticket: ?u64 = null,
    next_poll: u64 = 0,
    finished: bool = false,
};

pub fn reset(self: *Ui) void {
    if (self.quick) |*live| live.record.deinit(self.allocator);
    self.quick = null;
}

// Use the already displayed conversation, including in-flight user input
// committed to the transcript. Never touch the worker's mutable history.
pub fn snapshot(self: *const Ui, a: std.mem.Allocator) ![]const u8 {
    var out = std.Io.Writer.Allocating.init(a);
    defer out.deinit();
    const writer = &out.writer;
    const records = self.records.items;
    const floor = records.len -| 256;
    var latest: ?usize = null;
    // A long-running task may have hundreds of tool rows since its prompt.
    // Locate that one prompt independently of the window for recent details.
    var i = records.len;
    while (i > 0) {
        i -= 1;
        if (records[i].kind == .user and !std.mem.startsWith(u8, records[i].body.items, "!")) {
            latest = i;
            try writer.print("Current user goal: {s}\n", .{quick.prefix(records[i].body.items, 1400)});
            break;
        }
    }
    if (self.active_tool) |tool| try writer.print("Active tool: {s}\n", .{@tagName(tool.caption.kind)});
    var dialogue: usize = 0;
    var tools: usize = 0;
    i = records.len;
    while (i > floor and out.written().len < quick.max_context) {
        i -= 1;
        const row = &records[i];
        switch (row.kind) {
            .user, .assistant => {
                if (i == latest or dialogue >= 6 or row.body.items.len == 0) continue;
                if (row.kind == .user and row.body.items[0] == '!') continue;
                try writer.print("{s}: {s}\n", .{ @tagName(row.kind), quick.prefix(row.body.items, 1024) });
                dialogue += 1;
            },
            .tool => {
                // Only typed operation and outcome, never arguments or output.
                if (!row.command_row or row.command_spans.items.len == 0 or tools >= 6) continue;
                try writer.print("Tool: {s} {s}\n", .{ @tagName(row.tool_kind), @tagName(row.command_spans.items[0].outcome) });
                tools += 1;
            },
            else => {},
        }
    }
    return a.dupe(u8, quick.prefix(out.written(), quick.max_context));
}

pub fn submit(self: *Ui, question: []const u8) !void {
    if (self.permission != null or self.stop_open or self.secret_mode or self.secret_quarantine or self.jobs != null) return;
    if (question.len == 0 or question.len > quick.max_question) {
        self.setNotice(.warning, if (question.len == 0) "Usage: /q question" else "Question too long");
        return;
    }
    if (self.quick != null) {
        self.setNotice(.warning, "Quick answer in progress. Draft kept.");
        return;
    }
    const context = try snapshot(self, self.allocator);
    defer self.allocator.free(context);
    self.quick = .{};
    errdefer reset(self);
    const live = &self.quick.?;
    try live.record.append(self.allocator, question);
    try live.record.append(self.allocator, "\n");
    live.start = live.record.body.items.len;
    send(self, .{ .start = .{ .question = question, .context = context } }) catch {
        reset(self);
        self.setNotice(.warning, "Quick answer unavailable. Draft kept.");
        return;
    };
    self.welcome_enabled = false;
    self.wipeEditor();
    self.parser.stop_feed = true;
    self.requestDraw();
}

fn send(self: *Ui, request: quick.Request) !void {
    if (self.connection.async_actions) |channel| {
        // Poll receipts have no ownership of the editor or the main task.
        const epoch = self.remote().?.snapshot().control_epoch;
        self.quick.?.ticket = try channel.start(epoch, .{ .quick = request });
    } else {
        const run = self.connection.quick_fn orelse return error.Unavailable;
        const reply = try run(self.connection.context, self.allocator, request);
        defer reply.deinit(self.allocator);
        try receive(self, request, reply);
    }
}

fn receive(self: *Ui, request: quick.Request, reply: quick.Reply) !void {
    try accept(self, reply);
    // Only a successful start belongs in local recall. Polls, rejected
    // questions and the answer itself must never create another entry.
    if (request == .start and reply.status != .failed) {
        self.input_history.rememberQuick(self.allocator, request.start.question) catch
            self.setNotice(.warning, "Quick question unavailable in input history");
    }
}

fn accept(self: *Ui, reply: quick.Reply) !void {
    const live = &self.quick.?;
    live.ticket = null;
    live.next_poll = self.clock_ms +| 60;
    if (reply.status == .streaming and reply.text.len == 0) return;
    // A final response replaces all provisional deltas, including revisions.
    if (reply.status != .streaming) {
        live.record.body.shrinkRetainingCapacity(live.start);
        live.record.invalidate();
        live.finished = true;
    }
    if (live.record.body.items.len - live.start + reply.text.len > quick.max_answer) return error.InputTooLarge;
    try live.record.append(self.allocator, reply.text);
    if (reply.status == .failed or reply.status == .truncated) {
        if (reply.text.len != 0) try live.record.append(self.allocator, "\n");
        try live.record.append(self.allocator, if (reply.status == .failed) "Quick answer unavailable." else "Answer truncated.");
    }
    self.requestDraw();
}

fn failed(self: *Ui) void {
    accept(self, .{ .status = .failed, .text = "" }) catch reset(self);
}

pub fn complete(self: *Ui, result: *const remote.Completion) void {
    const live = self.quick orelse return;
    if (live.ticket != result.request.ticket) return;
    if (result.obsolete) {
        reset(self);
        self.requestDraw();
        return;
    }
    // The first /q in a launcher can create the session. Adopt its epoch
    // here, before pumpRemote treats it as a switch and clears the preview.
    if (result.request.action.quick == .start and self.remote_epoch == 0)
        self.remote_epoch = self.remote().?.snapshot().control_epoch;
    if (result.failure != null or result.value != .quick) return failed(self);
    receive(self, result.request.action.quick, result.value.quick) catch failed(self);
}

pub fn pump(self: *Ui) !void {
    const live = if (self.quick) |*value| value else return;
    if (live.ticket != null) return;
    if (!live.finished and self.clock_ms >= live.next_poll)
        send(self, .{ .poll = live.record.body.items.len - live.start }) catch return failed(self);
    if (!live.finished) return;
    _ = try self.add(.quick, live.record.body.items);
    reset(self);
}
