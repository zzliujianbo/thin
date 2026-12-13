test "unconsumed body and views retain every ordered event beyond former queue capacity" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [4096]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path);
    const client = try Client.init(a, io, null, .foreground, path[0..n], path[0..n]);
    defer client.deinit();
    var owner: Communication = .{ .client = client, .a = a, .io = io, .wake = try Wakeup.init(), .ready = try Wakeup.init(), .identity = Communication.Identity.of(client), .revision = 0, .stream_revision = 0 };
    defer owner.wake.deinit();
    defer owner.ready.deinit();
    defer std.debug.assert(std.c.pthread_mutex_destroy(&owner.mutex) == .SUCCESS);
    defer {
        for (owner.displays.items[owner.display_head..]) |*display| display.deinit();
        owner.displays.deinit(a);
    }
    // The consumer may inspect the queue without removing the first delta.
    // A later merge must wake it again even though the queue stayed nonempty.
    var readable = [_]std.c.pollfd{.{ .fd = owner.ready.fd, .events = std.c.POLL.IN, .revents = 0 }};
    try owner.publish(.{ .generation = 1, .value = .{ .event = try session.ownEvent(a, 1, .{ .text = "x" }) } });
    try std.testing.expectEqual(@as(c_int, 1), std.c.poll(&readable, 1, 0));
    owner.ready.drain();
    try std.testing.expectEqual(@as(c_int, 0), std.c.poll(&readable, 1, 0));
    for (1..1600) |_| try owner.publish(.{ .generation = 1, .value = .{ .event = try session.ownEvent(a, 1, .{ .text = "x" }) } });
    try std.testing.expectEqual(@as(usize, 1), owner.displays.items.len);
    try std.testing.expectEqual(@as(c_int, 1), std.c.poll(&readable, 1, 0));
    // A batch has spare geometric capacity, not an exact-size realloc per delta.
    const merged = owner.displays.items[0].value.event;
    try std.testing.expect(merged.storage.len > merged.event.text.len);
    try std.testing.expect(merged.storage.len <= session.max_item_bytes);
    try owner.publish(.{ .generation = 1, .value = .{ .event = try session.ownEvent(a, 1, .{ .state = .calling_model }) } });
    try owner.publish(.{ .generation = 1, .value = .{ .event = try session.ownEvent(a, 1, .{ .text = "after" }) } });
    try owner.publish(.{ .generation = 1, .value = .{ .view = try owner.view(true) } });
    try owner.publish(.{ .generation = 1, .value = .{ .event = try session.ownEvent(a, 1, .{ .text = "view-after" }) } });
    try owner.publish(.{ .generation = 2, .value = .{ .event = try session.ownEvent(a, 1, .{ .text = "new-generation" }) } });
    try std.testing.expectEqual(@as(usize, 6), owner.displays.items.len);
    for (0..6) |index| {
        var display = (try owner.popDisplay()).?;
        defer display.deinit();
        try std.testing.expectEqual(@as(u64, if (index == 5) 2 else 1), display.generation);
        switch (index) {
            0 => {
                const body = display.value.event.event.text;
                try std.testing.expectEqual(@as(usize, 1600), body.len);
                for (body) |byte| try std.testing.expectEqual(@as(u8, 'x'), byte);
            },
            1 => try std.testing.expectEqual(.calling_model, display.value.event.event.state),
            2 => try std.testing.expectEqualStrings("after", display.value.event.event.text),
            3 => try std.testing.expect(display.value == .view),
            4 => try std.testing.expectEqualStrings("view-after", display.value.event.event.text),
            5 => try std.testing.expectEqualStrings("new-generation", display.value.event.event.text),
            else => unreachable,
        }
    }
    try std.testing.expectEqual(@as(usize, 0), owner.displays.items.len);
    try std.testing.expect((try owner.popDisplay()) == null);

    var fds = [_]std.c.pollfd{.{ .fd = owner.wake.fd, .events = std.c.POLL.IN, .revents = 0 }};
    try std.testing.expectEqual(@as(c_int, 0), std.c.poll(&fds, 1, 0));

    // Noncoalescible canonical rows independently cross the old queue capacity.
    // Distinct ids and payloads prove that no row was dropped or reordered.
    for (0..1600) |index| {
        var text: [32]u8 = undefined;
        const body = try std.fmt.bufPrint(&text, "row-{d}", .{index});
        var item = try session.ownEvent(a, 1, .{ .user_committed = .{ .id = @intCast(index + 1), .text = body } });
        errdefer item.deinit();
        try owner.publish(.{ .generation = 2, .value = .{ .event = item } });
    }
    try std.testing.expectEqual(@as(usize, 1600), owner.displays.items.len);
    for (0..1600) |index| {
        var display = (try owner.popDisplay()).?;
        defer display.deinit();
        try std.testing.expectEqual(@as(u64, 2), display.generation);
        const row = display.value.event.event.user_committed;
        try std.testing.expectEqual(@as(u64, @intCast(index + 1)), row.id);
        var text: [32]u8 = undefined;
        try std.testing.expectEqualStrings(try std.fmt.bufPrint(&text, "row-{d}", .{index}), row.text);
    }
    try std.testing.expectEqual(@as(usize, 0), owner.displays.items.len);
    try std.testing.expect((try owner.popDisplay()) == null);

    // Crossing the batch boundary preserves the next whole source item, and
    // an individually oversized source remains complete instead of clipped.
    const near_batch = try a.alloc(u8, session.max_item_bytes - 1);
    defer a.free(near_batch);
    @memset(near_batch, 'b');
    const oversized = try a.alloc(u8, session.max_item_bytes + 17);
    defer a.free(oversized);
    @memset(oversized, 'q');
    oversized[session.max_item_bytes] = 'Z';
    const sources = [_][]const u8{ near_batch, "cd", oversized, "tail" };
    for (sources) |body| {
        var item = try session.ownEvent(a, 1, .{ .text = body });
        errdefer item.deinit();
        try owner.publish(.{ .generation = 2, .value = .{ .event = item } });
    }
    try std.testing.expectEqual(@as(usize, 4), owner.displays.items.len);
    for (sources) |body| {
        var display = (try owner.popDisplay()).?;
        defer display.deinit();
        try std.testing.expectEqual(@as(u64, 2), display.generation);
        try std.testing.expect(!display.value.event.display_truncated);
        try std.testing.expect(display.value.event.canonical_complete);
        try std.testing.expectEqualStrings(body, display.value.event.event.text);
    }
    try std.testing.expectEqual(@as(usize, 0), owner.displays.items.len);
    try std.testing.expect((try owner.popDisplay()) == null);
}
test "display FIFO amortizes consumed prefixes and preserves append after pop ownership" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [4096]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path);
    const client = try Client.init(a, io, null, .foreground, path[0..n], path[0..n]);
    defer client.deinit();
    var owner: Communication = .{ .client = client, .a = a, .io = io, .wake = try Wakeup.init(), .ready = try Wakeup.init(), .identity = Communication.Identity.of(client), .revision = 0, .stream_revision = 0 };
    defer owner.wake.deinit();
    defer owner.ready.deinit();
    defer std.debug.assert(std.c.pthread_mutex_destroy(&owner.mutex) == .SUCCESS);
    defer {
        for (owner.displays.items[owner.display_head..]) |*display| display.deinit();
        owner.displays.deinit(a);
    }
    const Row = struct {
        fn publish(owner_: *Communication, id: usize) !void {
            var text: [32]u8 = undefined;
            var item = try session.ownEvent(owner_.a, 1, .{ .user_committed = .{ .id = @intCast(id), .text = try std.fmt.bufPrint(&text, "row-{d}", .{id}) } });
            errdefer item.deinit();
            try owner_.publish(.{ .generation = 1, .value = .{ .event = item } });
        }
        fn pop(owner_: *Communication, id: usize) !void {
            var display = (try owner_.popDisplay()).?;
            defer display.deinit();
            const row = display.value.event.event.user_committed;
            try std.testing.expectEqual(@as(u64, @intCast(id)), row.id);
            var text: [32]u8 = undefined;
            try std.testing.expectEqualStrings(try std.fmt.bufPrint(&text, "row-{d}", .{id}), row.text);
        }
    };
    for (0..1000) |id| try Row.publish(&owner, id);
    for (0..300) |id| try Row.pop(&owner, id);
    try std.testing.expectEqual(@as(usize, 300), owner.display_head);
    try std.testing.expectEqual(@as(usize, 1000), owner.displays.items.len);
    for (1000..1300) |id| try Row.publish(&owner, id);
    try std.testing.expectEqual(@as(usize, 1000), owner.displays.items.len - owner.display_head);
    for (300..1280) |id| try Row.pop(&owner, id);
    try std.testing.expectEqual(@as(usize, 20), owner.displays.items.len - owner.display_head);
    try std.testing.expect(owner.buffered());
    // Cleanup owns only the unpopped suffix; consumed copies must not be freed.
}
test "display FIFO publication OOM retains the caller item" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var owner: Communication = .{ .client = undefined, .a = a, .io = io, .wake = try Wakeup.init(), .ready = try Wakeup.init(), .identity = undefined, .revision = 0, .stream_revision = 0 };
    defer owner.wake.deinit();
    defer owner.ready.deinit();
    defer owner.displays.deinit(a);
    defer std.debug.assert(std.c.pthread_mutex_destroy(&owner.mutex) == .SUCCESS);
    var item = try session.ownEvent(a, 1, .{ .text = "still owned" });
    defer item.deinit();
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    owner.a = failing.allocator();
    try std.testing.expectError(error.OutOfMemory, owner.publish(.{ .generation = 1, .value = .{ .event = item } }));
    owner.a = a;
    try std.testing.expectEqualStrings("still owned", item.event.text);
    try std.testing.expectEqual(@as(usize, 0), owner.displays.items.len);
    try std.testing.expectEqual(@as(usize, 0), owner.display_head);
    try std.testing.expect(!owner.buffered());
}
test "queued asynchronous rejections keep the cause with its ticket" {
    const a = std.testing.allocator;
    const client = try Client.init(a, std.testing.io, null, .foreground, "/test", "/test");
    defer client.deinit();
    const owner = try a.create(Communication);
    owner.* = .{ .client = client, .a = a, .io = std.testing.io, .wake = try Wakeup.init(), .ready = try Wakeup.init(), .identity = Communication.Identity.of(client), .revision = 0, .stream_revision = 0 };
    defer owner.deinit();
    const perform = struct {
        fn run(_: *Client, _: u64, cmd: action.Action) !action.Value {
            return if (cmd == .model) error.DefaultModelUnavailable else error.Transport;
        }
    }.run;
    const first = try owner.submit(owner.generation, 0, .{ .model = "owned/absent" });
    const second = try owner.submit(owner.generation, 0, .refresh_models);
    // A single pulse covers both submissions, but the loop handles only one
    // control per round. The second must not wait for the idle poll timeout.
    var descriptors = [_]std.c.pollfd{.{ .fd = owner.wake.fd, .events = std.c.POLL.IN }};
    owner.wake.drain();
    owner.executeUsing(owner.takeRequest().?, perform);
    try std.testing.expectEqual(@as(c_int, 1), std.c.poll(&descriptors, 1, 0));
    owner.wake.drain();
    owner.executeUsing(owner.takeRequest().?, perform);
    try std.testing.expectEqual(@as(c_int, 0), std.c.poll(&descriptors, 1, 0));
    var one = owner.popCompletion().?;
    defer one.deinit();
    var two = owner.popCompletion().?;
    defer two.deinit();
    try std.testing.expectEqual(first, one.completion.request.ticket);
    try std.testing.expectEqual(second, two.completion.request.ticket);
    try std.testing.expectEqualStrings("Model unavailable", session.describe(one.completion.failure.?));
    try std.testing.expectEqual(error.Transport, two.completion.failure.?);
}

test "obsolete browser submission is wiped before completion leaves the owner" {
    const a = std.testing.allocator;
    const client = try Client.init(a, std.testing.io, null, .foreground, "/test", "/test");
    defer client.deinit();
    var owner: Communication = .{ .client = client, .a = a, .io = std.testing.io, .wake = try Wakeup.init(), .ready = try Wakeup.init(), .identity = Communication.Identity.of(client), .revision = 0, .stream_revision = 0 };
    defer owner.wake.deinit();
    defer owner.ready.deinit();
    defer owner.requests.deinit(a);
    defer owner.completions.deinit(a);
    defer std.debug.assert(std.c.pthread_mutex_destroy(&owner.mutex) == .SUCCESS);
    const ticket = try owner.submit(owner.generation + 1, 1, .{ .codex_login = .{ .action = .{ .submit = "synthetic-private" }, .generation = 4 } });
    const request = owner.takeRequest().?;
    const owned_bytes = request.action.codex_login.action.submit;
    owner.execute(request);
    var completed = owner.popCompletion().?;
    defer completed.deinit();
    try std.testing.expectEqual(error.StaleControl, completed.completion.failure.?);
    try std.testing.expectEqual(ticket, completed.completion.request.ticket);
    try std.testing.expectEqual(@as(usize, 0), completed.completion.request.action.codex_login.action.submit.len);
    try std.testing.expect(std.mem.allEqual(u8, owned_bytes, 0));
}

test "committed cd new and resume survive projection OOM without replay or crossing equal epochs" {
    const a = std.testing.allocator;
    const id_a = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa".*;
    const id_b = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb".*;
    const Performer = struct {
        fn run(client: *Client, epoch: u64, value: action.Action) !action.Value {
            try std.testing.expectEqual(@as(u64, 1), epoch);
            try std.testing.expect(value == .manage);
            // Emulate only the management commit. Projection, publication,
            // owned request, stale controls and Frontend adoption are real.
            client.view_serial += 1;
            client.session = id_b;
            return .{ .managed = .{ .switched = true } };
        }
    };
    const Case = struct { manage: session.Manage, exit: bool = false };
    for ([_]Case{
        .{ .manage = .{ .change_directory = "/B" } },
        .{ .manage = .new_session },
        .{ .manage = .{ .@"resume" = .{ .id = id_b } } },
        .{ .manage = .new_session, .exit = true },
    }) |case| {
        var fail = std.testing.FailingAllocator.init(a, .{});
        const client = try Client.init(fail.allocator(), std.testing.io, null, .foreground, "/A", "/A");
        defer client.deinit();
        client.epoch = 1;
        client.session = id_a;
        const owner = try a.create(Communication);
        owner.* = .{ .client = client, .a = a, .io = std.testing.io, .wake = try Wakeup.init(), .ready = try Wakeup.init(), .identity = Communication.Identity.of(client), .revision = client.publication_revision, .stream_revision = 0 };
        defer owner.deinit();
        var front: @import("frontend.zig").Frontend = .{ .a = a, .communication = owner, .view = try client.exportProjection(), .revision = client.publication_revision };
        defer front.view.deinit();
        defer if (front.retired) |old| old.deinit();
        const connection = front.connection();
        const channel = connection.async_actions.?;
        const ticket = try channel.start(1, .{ .manage = case.manage });
        fail.fail_index = fail.alloc_index + 1; // Projection allocated; its owned arena fails.
        owner.executeUsing(owner.takeRequest().?, Performer.run);
        try std.testing.expect(fail.has_induced_failure and owner.pending_switch != null);
        try std.testing.expect(channel.poll() == null and !owner.publishSwitch());
        try std.testing.expectEqual(id_a, connection.current().session_id.?);
        try std.testing.expectEqual(@as(u64, 2), owner.generation);
        try std.testing.expectEqual(@as(u64, 1), front.generation);
        if (case.exit) {
            owner.stop.cancel();
            try owner.loop(); // Persistent OOM must not hold shutdown hostage.
            try std.testing.expect(channel.poll() == null and client.view_serial == 1);
            continue; // deinit releases the unpublished receipt and its request.
        }
        // An old-view cancellation is answered, never applied to B or used as
        // the vehicle to publish B to the frontend before the switch ticket.
        const cancel_ticket = try channel.start(1, .cancel);
        owner.executeUsing(owner.takeRequest().?, Performer.run);
        var canceled = channel.poll().?;
        defer canceled.deinit();
        try std.testing.expectEqual(cancel_ticket, canceled.request.ticket);
        try std.testing.expectEqual(error.StaleControl, canceled.failure.?);
        try std.testing.expectEqual(id_a, connection.current().session_id.?);
        const old_submit = try channel.start(1, .{ .submit = .{ .kind = .prompt, .text = "A only" } });
        fail.fail_index = std.math.maxInt(usize);
        try std.testing.expect(owner.publishSwitch());
        owner.executeUsing(owner.takeRequest().?, Performer.run);
        // The UI may have already polled completions this iteration. Even an
        // ordered display projection cannot overtake the switching receipt.
        try owner.publish(.{ .generation = owner.generation, .value = .{ .view = try owner.view(true) } });
        const session_client = connection.session_client.?;
        try std.testing.expect(!session_client.buffered());
        try std.testing.expect((try session_client.poll(a)) == null);
        try std.testing.expectEqual(id_a, connection.current().session_id.?);
        var switched = channel.poll().?;
        defer switched.deinit();
        try std.testing.expectEqual(ticket, switched.request.ticket);
        try std.testing.expect(switched.failure == null and !switched.obsolete and switched.value.managed.switched);
        try std.testing.expectEqual(id_b, connection.current().session_id.?);
        try std.testing.expectEqual(@as(u64, 1), session_client.snapshot().control_epoch);
        try std.testing.expectEqual(owner.generation, front.generation);
        var rejected = channel.poll().?;
        defer rejected.deinit();
        try std.testing.expectEqual(old_submit, rejected.request.ticket);
        try std.testing.expect(rejected.obsolete and rejected.failure != null and rejected.failure.? == error.StaleControl);
        try std.testing.expect(session_client.buffered());
        try std.testing.expect((try session_client.poll(a)) == null and !session_client.buffered());
        try std.testing.expect(owner.publishSwitch() and channel.poll() == null and owner.takeRequest() == null);
        try std.testing.expectEqual(@as(u64, 1), client.view_serial); // Exactly one management commit.
    }
}

test "child status handoff display projection failure leaves no pending view to publish or destroy" {
    const a = std.testing.allocator;
    var fail = std.testing.FailingAllocator.init(a, .{});
    const client = try Client.init(fail.allocator(), std.testing.io, null, .foreground, "/A", "/A");
    defer client.deinit();
    const owner = try a.create(Communication);
    owner.* = .{ .client = client, .a = a, .io = std.testing.io, .wake = try Wakeup.init(), .ready = try Wakeup.init(), .identity = Communication.Identity.of(client), .revision = client.publication_revision, .stream_revision = 0 };
    defer owner.deinit();
    client.publication_revision += 1;
    fail.fail_index = fail.alloc_index; // No Projection was allocated.
    try std.testing.expect(!try owner.produce());
    const engaged = owner.pending_view != null;
    if (engaged) owner.pending_view = null; // A failed implementation has no owned pointer to free.
    try std.testing.expect(!engaged);
    fail.fail_index = std.math.maxInt(usize);
    try std.testing.expect(try owner.produce());
    var display = (try owner.popDisplay()).?;
    defer display.deinit();
    try std.testing.expectEqual(client.publication_revision, display.value.view.revision);
}

test "child status handoff retries row clone and queue OOM before the exact ordered event" {
    const a = std.testing.allocator;
    var fail = std.testing.FailingAllocator.init(a, .{});
    const alloc = fail.allocator();
    const client = try Client.init(a, std.testing.io, null, .foreground, "/A", "/A");
    defer client.deinit();
    const owner = try alloc.create(Communication);
    owner.* = .{ .client = client, .a = alloc, .io = std.testing.io, .wake = try Wakeup.init(), .ready = try Wakeup.init(), .identity = Communication.Identity.of(client), .revision = client.publication_revision, .stream_revision = 0 };
    defer owner.deinit();
    const tasks: @import("../core/subagent_status.zig").View = .{ .revision = 4, .rows = &.{ .{ .id = 2 }, .{ .id = 7 } } };
    client.state.tasks = tasks;
    client.activity_tasks_changed = true;
    client.publication_revision += 1;
    client.activity_publication_revision = client.publication_revision;
    var ordered = try session.ownEvent(a, 5, .{ .text = "ordered" });
    ordered.delivery_epoch = 5;
    ordered.delivery_first_sequence = 11;
    ordered.delivery_sequence = 13;
    try client.pending.append(a, ordered);
    fail.fail_index = fail.alloc_index;
    try std.testing.expect(!try owner.produce()); // Replacement row clone.
    try std.testing.expectEqual(@as(usize, 1), client.pending.items.len);
    try std.testing.expect(owner.pending_view == null and !owner.buffered());
    fail.fail_index = fail.alloc_index + 1;
    try std.testing.expect(!try owner.produce()); // FIFO allocation AFTER the clone.
    try std.testing.expect(owner.pending_view != null and owner.pending_event != null and !owner.buffered());
    fail.fail_index = std.math.maxInt(usize);
    try std.testing.expect(try owner.produce());
    var change = (try owner.popDisplay()).?;
    defer change.deinit();
    try std.testing.expect(tasks.eql(change.value.activity.tasks.?));
    var event = (try owner.popDisplay()).?;
    defer event.deinit();
    try std.testing.expectEqual(@as(u64, 5), event.value.event.delivery_epoch);
    try std.testing.expectEqual(@as(u64, 11), event.value.event.delivery_first_sequence);
    try std.testing.expectEqual(@as(u64, 13), event.value.event.delivery_sequence);
    try std.testing.expectEqualStrings("ordered", event.value.event.event.text);
    // FIFO capacity remains. A jobs-only delta owns exactly one bounded copy
    // and must not clone the independent, nonempty child registry as well.
    const bg = @import("../core/background_status.zig");
    var rows: [3]bg.Job = undefined;
    for (&rows, [_][]const u8{ "one", "two", "three" }) |*row, id| row.* = .{ .id = .from(id), .command = .from("work"), .started_ms = 9 };
    for (1..4) |count| {
        client.activity_tasks_changed = false;
        client.state.background = .{ .active_count = count, .latest = rows[count - 1], .preview = rows[0..count] };
        fail.fail_index = fail.alloc_index + 1;
        client.publication_revision += 1;
        client.activity_publication_revision = client.publication_revision;
        try std.testing.expect(try owner.produce());
        var jobs = (try owner.popDisplay()).?;
        defer jobs.deinit();
        try std.testing.expect(jobs.value.activity.tasks == null);
        try std.testing.expectEqual(count, jobs.value.activity.jobs.?.active_count);
        try std.testing.expect(client.state.background.eql(jobs.value.activity.jobs.?));
        try std.testing.expect(client.state.background.rows().ptr != jobs.value.activity.jobs.?.rows().ptr);
    }
    try std.testing.expect((try owner.popDisplay()) == null);
}

test "child status handoff deferred display failure detaches only the view that failed during resume" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const unix = @import("unix.zig");
    for ([_]bool{ false, true }) |switched| {
        const client = try Client.init(a, io, null, .foreground, "/A", "/A");
        defer client.deinit();
        const pair = try unix.socketPair();
        defer _ = std.c.close(pair[1]);
        client.conn = unix.Connection.init(a, pair[0], .{ .pid = 0, .uid = 0, .gid = 0 });
        client.epoch = 1;
        client.session = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa".*;
        const owner = try a.create(Communication);
        owner.* = .{ .client = client, .a = a, .io = io, .wake = try Wakeup.init(), .ready = try Wakeup.init(), .identity = Communication.Identity.of(client), .revision = client.publication_revision, .stream_revision = 0 };
        defer owner.deinit();

        // A malformed frame during control wait is a real decode failure,
        // unlike retryable allocation pressure in the display FIFO.
        const Receiver = @import("stream_receiver.zig").Receiver;
        const stream = try a.create(Receiver);
        stream.* = .{ .a = a, .io = io, .endpoint = try a.dupe(u8, "test"), .uid = client.uid, .epoch = 1, .resume_wake = try Wakeup.init(), .ready = try Wakeup.init() };
        client.stream = stream;
        try stream.frames.append(a, try a.dupe(u8, "{}"));
        stream.count = 1;
        stream.bytes = 2;
        client.in_wait_progress = true;
        owner.command_inflight = true;
        try Communication.progress(owner);
        client.in_wait_progress = false;
        owner.command_inflight = false;
        try std.testing.expect(owner.deferred_failure != null);
        if (switched) {
            // Model an adopted controller with the same wire epoch. Use a real,
            // distinct descriptor so applying A's failure would close B's peer.
            client.conn.?.close();
            const replacement = try unix.socketPair();
            defer _ = std.c.close(replacement[1]);
            client.conn = unix.Connection.init(a, replacement[0], .{ .pid = 0, .uid = 0, .gid = 0 });
            client.session = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb".*;
            client.view_serial += 1;
            owner.synchronizeIdentity();
            owner.applyDeferredFailure();
            try std.testing.expect(client.conn != null and owner.failure == null);
            try client.conn.?.writeFrame("B", .{ .io = io, .timeout_ms = 500 });
        } else {
            owner.applyDeferredFailure();
            try std.testing.expect(client.conn == null and owner.failure != null);
            try std.testing.expectEqual(error.ProtocolError, owner.failure.?);
        }
        try std.testing.expect(owner.deferred_failure == null);
    }
}

test "inflight session switch cannot publish a new identity before completion" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [4096]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path);
    const client = try Client.init(a, io, null, .foreground, path[0..n], path[0..n]);
    defer client.deinit();
    var owner: Communication = .{ .client = client, .a = a, .io = io, .wake = try Wakeup.init(), .ready = try Wakeup.init(), .identity = Communication.Identity.of(client), .revision = client.publication_revision, .stream_revision = client.stream_publication_revision, .command_inflight = true };
    defer owner.wake.deinit();
    defer owner.ready.deinit();
    defer owner.displays.deinit(a);
    defer std.debug.assert(std.c.pthread_mutex_destroy(&owner.mutex) == .SUCCESS);
    owner.hold_configuration = true;
    client.publication_revision += 1;
    try std.testing.expect(!try owner.produce());
    try std.testing.expectEqual(@as(usize, 0), owner.displays.items.len);
    owner.hold_configuration = false;
    client.epoch += 1;
    try std.testing.expect(!try owner.produce());
    try std.testing.expectEqual(@as(usize, 0), owner.displays.items.len);
    try std.testing.expectEqual(@as(u64, 1), owner.generation);
    owner.command_inflight = false;
    try std.testing.expect(try owner.produce());
    var display = (try owner.popDisplay()).?;
    defer display.deinit();
    try std.testing.expectEqual(@as(u64, 2), display.generation);
    try std.testing.expectEqual(client.epoch, display.value.view.projection.snapshot.control_epoch);
}
test "UI ACK admission coalesces adjacent ranges keeps holes and never sends a control RPC" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [4096]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path);
    const client = try Client.init(a, io, null, .foreground, path[0..n], path[0..n]);
    defer client.deinit();
    var owner: Communication = .{ .client = client, .a = a, .io = io, .wake = try Wakeup.init(), .ready = try Wakeup.init(), .identity = Communication.Identity.of(client), .revision = 0, .stream_revision = 0 };
    defer owner.wake.deinit();
    defer owner.ready.deinit();
    defer owner.ack_ranges.deinit(a);
    defer std.debug.assert(std.c.pthread_mutex_destroy(&owner.mutex) == .SUCCESS);
    try std.testing.expectError(error.StaleControl, owner.acknowledgeRange(1, 0, 0, 5));
    try std.testing.expectError(error.InvalidInput, owner.acknowledgeRange(1, 3, 9, 4));
    try owner.acknowledgeRange(1, 3, 10, 20);
    try owner.acknowledgeRange(1, 3, 21, 30);
    try owner.acknowledgeRange(1, 3, 40, 50);
    try owner.acknowledgeRange(1, 3, 0, 9);
    try std.testing.expectEqual(@as(u64, 3), owner.ack_epoch);
    try std.testing.expectEqualSlices(AckRanges.Range, &.{ .{ .first = 0, .last = 30 }, .{ .first = 40, .last = 50 } }, owner.ack_ranges.items.items);
    owner.forwardAck();
    try std.testing.expectEqual(@as(usize, 0), owner.ack_ranges.count());
    try std.testing.expectEqual(@as(usize, 0), owner.ack_frozen);
    // Another worker can have the same session ID and the same wire epoch.
    // Changing only the adopted view must retire its predecessor's ranges.
    try owner.acknowledgeRange(1, 3, 40, 50);
    client.view_serial += 1;
    owner.synchronizeIdentity();
    try std.testing.expectEqual(@as(usize, 0), owner.ack_ranges.count());
    try std.testing.expectError(error.StaleControl, owner.acknowledgeRange(1, 3, 40, 50));
    try owner.acknowledgeRange(2, 3, 1, 1);
    owner.stop.cancel();
    try std.testing.expectError(error.Canceled, owner.acknowledgeRange(2, 3, 60, 70));
}

test "scheduled body wait batches one text run but never hides an event boundary" {
    const a = std.testing.allocator;
    var owner: Communication = .{ .client = undefined, .a = a, .io = std.testing.io, .wake = undefined, .ready = try Wakeup.init(), .identity = undefined, .revision = 0, .stream_revision = 0 };
    defer owner.ready.deinit();
    defer std.debug.assert(std.c.pthread_mutex_destroy(&owner.mutex) == .SUCCESS);
    defer {
        for (owner.displays.items[owner.display_head..]) |*display| display.deinit();
        owner.displays.deinit(a);
    }
    var readable = [_]std.c.pollfd{.{ .fd = owner.ready.fd, .events = std.c.POLL.IN, .revents = 0 }};
    owner.body_wait.store(true, .release);
    for (1..4) |seq| {
        var item = try session.ownEvent(a, 1, .{ .text = "x" });
        item.delivery_sequence = seq;
        item.delivery_epoch = 1;
        try owner.publish(.{ .generation = 1, .value = .{ .event = item } });
    }
    try std.testing.expect(owner.buffered());
    try std.testing.expectEqual(@as(c_int, 0), std.c.poll(&readable, 1, 0));
    // A missing sequence cannot be folded into delivery proof for the first run.
    var separate = try session.ownEvent(a, 1, .{ .text = "y" });
    separate.delivery_sequence = 5;
    separate.delivery_epoch = 1;
    try owner.publish(.{ .generation = 1, .value = .{ .event = separate } });
    try std.testing.expectEqual(@as(c_int, 1), std.c.poll(&readable, 1, 0));
    owner.ready.drain();
    var first = (try owner.popDisplay()).?;
    defer first.deinit();
    try std.testing.expectEqualStrings("xxx", first.value.event.event.text);
    try std.testing.expectEqual(1, first.value.event.delivery_first_sequence);
    try std.testing.expectEqual(3, first.value.event.delivery_sequence);
    var second = (try owner.popDisplay()).?;
    defer second.deinit();
    try std.testing.expectEqual(5, second.value.event.delivery_sequence);

    try owner.publish(.{ .generation = 1, .value = .{ .event = try session.ownEvent(a, 1, .{ .reasoning = "r" }) } });
    try std.testing.expectEqual(@as(c_int, 0), std.c.poll(&readable, 1, 0));
    try owner.publish(.{ .generation = 1, .value = .{ .event = try session.ownEvent(a, 1, .{ .state = .calling_model }) } });
    try std.testing.expectEqual(@as(c_int, 1), std.c.poll(&readable, 1, 0));
    owner.ready.drain();
    while (try owner.popDisplay()) |display| {
        var value = display;
        value.deinit();
    }

    var replay = try session.ownEvent(a, 1, .{ .text = "restored" });
    replay.history_replay = true;
    try owner.publish(.{ .generation = 1, .value = .{ .event = replay } });
    try std.testing.expectEqual(@as(c_int, 1), std.c.poll(&readable, 1, 0));
}

test "ACK handoff freezes the copied range while UI receipts extend and precede it" {
    const a = std.testing.allocator;
    var owner: Communication = .{ .client = undefined, .a = a, .io = std.testing.io, .wake = try Wakeup.init(), .ready = undefined, .identity = undefined, .revision = 0, .stream_revision = 0 };
    defer owner.wake.deinit();
    defer owner.ack_ranges.deinit(a);
    defer std.debug.assert(std.c.pthread_mutex_destroy(&owner.mutex) == .SUCCESS);
    try owner.acknowledgeRange(1, 3, 10, 20);
    const first = owner.claimAck().?;
    try owner.acknowledgeRange(1, 3, 21, 30);
    try std.testing.expectEqual(AckRanges.Range{ .first = 10, .last = 20 }, first.range);
    const second = owner.claimAck().?;
    try std.testing.expectEqual(AckRanges.Range{ .first = 21, .last = 30 }, second.range);
    // A retry must merge with later receipts without resending the accepted
    // prefix or bridging the missing sequence numbers.
    try owner.acknowledgeRange(1, 3, 31, 35);
    try owner.acknowledgeRange(1, 3, 1, 5);
    owner.failedAck(second.epoch, error.Unavailable);
    try std.testing.expectEqual(0, owner.ack_frozen);
    try std.testing.expectEqual(2, owner.ack_ranges.count());
    try std.testing.expectEqual(AckRanges.Range{ .first = 1, .last = 5 }, owner.claimAck().?.range);
    try std.testing.expectEqual(AckRanges.Range{ .first = 21, .last = 35 }, owner.claimAck().?.range);
    try std.testing.expect(owner.claimAck() == null);

    try owner.acknowledgeRange(1, 3, 40, 50);
    const stale = owner.claimAck().?;
    try owner.acknowledgeRange(1, 4, 1, 2);
    owner.failedAck(stale.epoch, error.StaleControl);
    const fresh = owner.claimAck().?;
    try std.testing.expectEqual(4, fresh.epoch);
    try std.testing.expectEqual(AckRanges.Range{ .first = 1, .last = 2 }, fresh.range);
    try std.testing.expect(owner.claimAck() == null);
}

test "continuous ACK admission yields to controls and wakes for the remaining proof" {
    const a = std.testing.allocator;
    var owner: Communication = .{ .client = undefined, .a = a, .io = std.testing.io, .wake = try Wakeup.init(), .ready = undefined, .identity = undefined, .revision = 0, .stream_revision = 0 };
    defer owner.wake.deinit();
    defer owner.ack_ranges.deinit(a);
    defer std.debug.assert(std.c.pthread_mutex_destroy(&owner.mutex) == .SUCCESS);
    for (1..Communication.ack_batch_limit + 1) |seq| {
        try owner.acknowledgeRange(1, 3, seq, seq);
        try std.testing.expectEqual(seq, owner.claimAck().?.range.last);
    }
    const next = Communication.ack_batch_limit + 1;
    try owner.acknowledgeRange(1, 3, next, next);
    owner.wake.drain();
    try std.testing.expect(owner.claimAck() == null);
    try std.testing.expectEqual(1, owner.ack_ranges.count());
    var descriptors = [_]std.c.pollfd{.{ .fd = owner.wake.fd, .events = std.c.POLL.IN }};
    try std.testing.expectEqual(@as(c_int, 1), std.c.poll(&descriptors, 1, 0));
    owner.wake.drain();
    try std.testing.expectEqual(AckRanges.Range{ .first = next, .last = next }, owner.claimAck().?.range);
    try std.testing.expect(owner.claimAck() == null);
    try std.testing.expectEqual(@as(c_int, 0), std.c.poll(&descriptors, 1, 0));
}
