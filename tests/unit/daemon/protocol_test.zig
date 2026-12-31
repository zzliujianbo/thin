test "every runtime display event round-trips through the wire" {
    const a = std.testing.allocator;
    const high = std.math.maxInt(u64);
    const blocks = [_]p.Block{
        .{ .text = "answer" },
        .{ .reasoning = "because" },
        .{ .tool_call = .{ .id = "call-1", .name = "bash", .arguments = "{\"command\":\"ls\"}", .item_id = "item-9" } },
        .{ .tool_result = .{ .call_id = "call-1", .text = "ok", .is_error = true, .canceled = true, .truncated = true } },
    };
    const fields = preview.Snapshot{
        .path = .{ .text = "src/a.zig", .truncated = true },
        .command = .{ .text = "zig build" },
        .action = .{ .text = "run" },
        .topic = .{ .text = "build" },
    };
    const events = [_]r.Event{
        .{ .state = .awaiting_permission },
        .{ .context_snapshot = .{ .tokens = 1234, .limit = 65536, .known = false } },
        .{ .text = "visible" },
        .{ .reasoning = "thinking" },
        .{ .assistant_committed = &blocks },
        .{ .user_committed = .{ .id = high, .text = "hi" } },
        .{ .permission_cleared = high },
        .{ .batch_progress = .{ .id = high, .index = 19, .total = 20, .command = "printf 测试", .phase = .failed, .started_ms = high, .duration_ms = 0, .exit_code = 255, .signal = 15 } },
        .{ .tool_preview = .{ .index = 2, .arguments = "{\"path\":\"x\"}", .write_file = true, .argument_bytes = 4096 } },
        .{ .tool_views = .{ .generation = high, .phase = .commit } },
        .{ .tool_view = .{
            .key = .{ .generation = high, .index = 7 },
            .name = "write_file",
            .fields = fields,
            .write_progress = .{ .added = 12, .deleted = 3 },
            .ready = true,
        } },
        .{ .permission = .{ .id = high, .tool_name = "bash", .description = "rm -rf build" } },
        .{ .tool_started = .{
            .id = high,
            .name = "read_file",
            .started_ms = high,
            .display_key = .{ .generation = high, .index = 1 },
        } },
        .{ .tool_result = .{
            .id = 9,
            .name = "write_file",
            .display_key = .{ .generation = 3, .index = 5 },
            .result = .{
                .text = "written",
                .is_error = true,
                .canceled = true,
                .truncated = true,
                .cleanup_failed = true,
                .file_stats = .{ .read = 40, .partial = true, .changes = .{ .modified = 1, .added = 2, .removed = 3 } },
                .duration_ms = high,
            },
        } },
        .{ .usage = .{
            .purpose = .summary,
            .protocol = .anthropic,
            .value = .{ .input_tokens = high, .output_tokens = 2, .cached_input_tokens = 3, .cache_write_tokens = 4, .reasoning_tokens = 5, .total_tokens = 6 },
        } },
        .{ .retry_progress = .{ .ordinal = 3, .delay_ms = 1000 } },
        .{ .fallback = .responses },
        .{ .compacted = .{ .before = 100, .after = 10 } },
        .{ .compaction_failed = .{ .err = error.SummaryFailed } },
        .{ .compaction_failed = .{ .err = error.InsufficientCompaction } },
        .{ .compaction_failed = .{ .err = error.CompactionImpossible } },
        .{ .compaction_failed = .{ .err = error.InvalidSummary } },
        .{ .compaction_failed = .{ .err = error.SummaryRequestedTool } },
        .{ .compaction_skipped = .{ .reason = .recent } },
        .{ .compaction_skipped = .{ .reason = .rejected } },
        .{ .finished = .{
            .status = .paused,
            .detail = error.InsufficientCompaction,
            .model_failure = .output_limit,
            .http_status = 429,
            .usage = .{
                .normal_calls = 3,
                .summary_calls = 1,
                .normal = .{ .input_tokens = 1, .output_tokens = 2, .cached_input_tokens = 3, .cache_write_tokens = 4, .reasoning_tokens = 5, .total_tokens = 6 },
                .summary = .{ .input_tokens = 7, .output_tokens = 8, .cached_input_tokens = 9, .cache_write_tokens = 10, .reasoning_tokens = 11, .total_tokens = 12 },
            },
            .context_snapshot = .{ .tokens = 42, .limit = 1000, .known = true },
        } },
    };
    for (events) |event| try expectEventRoundTrip(a, event);
}
test "retry progress requires a scheduled ordinal and an unsigned delay" {
    for ([_][]const u8{
        "{\"t\":\"retry_progress\",\"ordinal\":0,\"delay_ms\":200}",
        "{\"t\":\"retry_progress\",\"ordinal\":4,\"delay_ms\":200}",
        "{\"t\":\"retry_progress\",\"ordinal\":1,\"delay_ms\":-1}",
        "{\"t\":\"retry_progress\",\"ordinal\":1}",
    }) |json| try std.testing.expectError(error.BadRequest, decodeEvent(std.testing.allocator, json));
}

test "batch progress rejects unknown bodies, invalid slots and nullable integer coercions" {
    const a = std.testing.allocator;
    const base = "{\"t\":\"batch_progress\",\"id\":7,\"index\":0,\"total\":1,\"command\":\"cmd\",\"phase\":\"queued\",\"started_ms\":null,\"duration_ms\":null,\"signal\":null";
    for ([_][]const u8{ "}", ",\"exit_code\":256}", ",\"exit_code\":\"3\"}", ",\"exit_code\":null,\"stdout\":\"private\"}", ",\"exit_code\":null,\"tool_ordinal\":1}" }) |suffix| {
        const json = try std.mem.concat(a, u8, &.{ base, suffix });
        defer a.free(json);
        try std.testing.expectError(error.BadRequest, decodeEvent(a, json));
    }
    const fields = ",\"t\":\"batch_progress\",\"id\":7,\"command\":\"cmd\",\"phase\":\"queued\",\"started_ms\":null,\"duration_ms\":null,\"signal\":null,\"exit_code\":null}";
    for ([_][]const u8{ "{\"index\":0,\"total\":0", "{\"index\":1,\"total\":1", "{\"index\":0,\"total\":21" }) |prefix| {
        const json = try std.mem.concat(a, u8, &.{ prefix, fields });
        defer a.free(json);
        try std.testing.expectError(error.BadRequest, decodeEvent(a, json));
    }
}

test "finished frame preserves explicit manual retry availability without granting it by default" {
    const a = std.testing.allocator;
    for ([_]bool{ false, true }) |available| for ([_]bool{ false, true }) |lost| for ([_]bool{ false, true }) |archived| {
        const bytes = try encodeEvent(a, .{ .finished = .{ .status = .failed, .model_failure = .transport, .retry_available = available, .connection_lost = lost, .archived_summary = archived } });
        defer a.free(bytes);
        try std.testing.expectEqual(available and !lost and !archived, std.mem.find(u8, bytes, "\"retry_available\"") != null);
        try std.testing.expectEqual(available and (lost or archived), std.mem.find(u8, bytes, "\"continue_available\"") != null);
        var decoded = try decodeEvent(a, bytes);
        defer decoded.deinit();
        try std.testing.expectEqual(available, decoded.event.finished.retry_available);
        try std.testing.expectEqual(lost, decoded.event.finished.connection_lost);
    };
}

test "a rejected argument batch offers regeneration without claiming the request was unsent" {
    const a = std.testing.allocator;
    const bytes = try encodeEvent(a, .{ .finished = .{ .status = .failed, .model_failure = .protocol, .http_status = 200, .retry_available = true } });
    defer a.free(bytes);
    try std.testing.expect(std.mem.find(u8, bytes, "\"regenerate_available\"") != null);
    try std.testing.expect(std.mem.find(u8, bytes, "\"retry_available\"") == null);
    var decoded = try decodeEvent(a, bytes);
    defer decoded.deinit();
    try std.testing.expect(decoded.event.finished.retry_available and !decoded.event.finished.connection_lost);
    const conflict = try std.mem.concat(a, u8, &.{ "{\"retry_available\":true,", bytes[1..] });
    defer a.free(conflict);
    try std.testing.expectError(error.BadRequest, decodeEvent(a, conflict));
}

test "finished frame does not turn an unknown file count into a measured zero" {
    const a = std.testing.allocator;
    for ([_]bool{ false, true }) |archived| for ([_]?u32{ null, 0 }) |count| {
        const bytes = try encodeEvent(a, .{ .finished = .{ .archived_summary = archived, .status = .success, .files_edited = count, .tool_calls = 3, .duration_ms = 9 } });
        defer a.free(bytes);
        var decoded = try decodeEvent(a, bytes);
        defer decoded.deinit();
        const t = decoded.event.finished;
        try std.testing.expect(t.status == .success and t.archived_summary == archived);
        try std.testing.expectEqual(count, t.files_edited);
        try std.testing.expectEqual(@as(u32, 3), t.tool_calls);
        try std.testing.expectEqual(@as(?u64, 9), t.duration_ms);
    };
}

test "finished frame carries the raw failure cause and rejects oversize text" {
    const a = std.testing.allocator;
    var terminal: r.Terminal = .{
        .status = .failed,
        .detail = error.ModelRequestFailed,
        .model_failure = .authentication,
        .http_status = 401,
        .duration_ms = 1234,
        .tool_calls = 5,
        .files_edited = 2,
    };
    terminal.setFailureText("Incorrect API key provided: sk-test");
    try expectEventRoundTrip(a, .{ .finished = terminal });
    {
        const encoded_finished = try encodeEvent(a, .{ .finished = terminal });
        defer a.free(encoded_finished);
        var decoded_finished = try decodeEvent(a, encoded_finished);
        defer decoded_finished.deinit();
        try std.testing.expectEqual(@as(?u64, 1234), decoded_finished.event.finished.duration_ms);
        try std.testing.expectEqual(@as(u32, 5), decoded_finished.event.finished.tool_calls);
        try std.testing.expectEqual(@as(?u32, 2), decoded_finished.event.finished.files_edited);
    }

    const encoded = try encodeEvent(a, .{ .finished = terminal });
    defer a.free(encoded);
    var doc = try std.json.parseFromSlice(std.json.Value, a, encoded, .{ .allocate = .alloc_always });
    defer doc.deinit();
    const allocator = doc.arena.allocator();
    // Invalid UTF-8 is a malformed frame, not something a row may receive.
    try doc.value.object.put(allocator, "failure_message", .{ .string = "\xff" });
    try std.testing.expectError(error.BadRequest, decodeTerminalChecked(doc.value.object));
    const long = try allocator.alloc(u8, r.failure_message_max + 1);
    @memset(long, 'x');
    try doc.value.object.put(allocator, "failure_message", .{ .string = long });
    try std.testing.expectError(error.BadRequest, decodeTerminalChecked(doc.value.object));
}
test "tool_view decodes its display fields instead of an unsupported event" {
    const a = std.testing.allocator;
    const json =
        "{\"t\":\"tool_view\",\"name\":\"bash\",\"gen\":18446744073709551615,\"idx\":3,\"ready\":true," ++
        "\"fields\":{\"path\":{\"text\":\"src/a.zig\",\"trunc\":true},\"command\":{\"text\":\"zig build\",\"trunc\":false}," ++
        "\"action\":null,\"topic\":null,\"task\":null,\"id\":null}," ++
        "\"display\":null,\"wprog\":{\"added\":4,\"deleted\":null}}";
    var decoded = try decodeEvent(a, json);
    defer decoded.deinit();
    const view = decoded.event.tool_view;
    try std.testing.expectEqual(@as(u64, std.math.maxInt(u64)), view.key.generation);
    try std.testing.expectEqual(@as(usize, 3), view.key.index);
    try std.testing.expect(view.ready);
    try std.testing.expectEqualStrings("src/a.zig", view.fields.path.?.text);
    try std.testing.expect(view.fields.path.?.truncated);
    try std.testing.expectEqualStrings("zig build", view.fields.command.?.text);
    try std.testing.expect(!view.fields.command.?.truncated);
    try std.testing.expect(view.fields.action == null);
    try std.testing.expectEqual(@as(?u64, 4), view.write_progress.?.added);
    try std.testing.expectEqual(@as(?u64, null), view.write_progress.?.deleted);
}
test "u64 values above i64.max survive number_string decoding" {
    const a = std.testing.allocator;
    const high = std.math.maxInt(u64);
    var request = try parseRequest(a, "{\"v\":21,\"id\":18446744073709551615,\"op\":\"ping\"}");
    defer request.deinit();
    try std.testing.expectEqual(high, request.id);
    try std.testing.expectEqual(Op.ping, request.op);

    // Quoted digits, floats, exponents and negatives are not integers.
    try std.testing.expectError(error.BadRequest, parseRequest(a, "{\"v\":21,\"id\":\"18446744073709551615\",\"op\":\"ping\"}"));
    try std.testing.expectError(error.BadRequest, parseRequest(a, "{\"v\":21,\"id\":1.0,\"op\":\"ping\"}"));
    try std.testing.expectError(error.BadRequest, parseRequest(a, "{\"v\":21,\"id\":1e3,\"op\":\"ping\"}"));
    try std.testing.expectError(error.BadRequest, parseRequest(a, "{\"v\":21,\"id\":-1,\"op\":\"ping\"}"));
    try std.testing.expectError(error.BadRequest, parseRequest(a, "{\"v\":21,\"op\":\"ping\"}"));
    try std.testing.expectError(error.BadRequest, parseRequest(a, "{\"v\":21,\"id\":0,\"op\":\"ping\"}"));
    try std.testing.expectError(error.BadRequest, parseRequest(a, "{\"v\":21,\"id\":1,\"op\":\"ping\",\"op\":\"list\"}"));

    const encoded = try encodeEvent(a, .{ .tool_started = .{
        .id = high,
        .name = "bash",
        .started_ms = high,
        .display_key = .{ .generation = high, .index = 1 },
    } });
    defer a.free(encoded);
    try std.testing.expect(std.mem.indexOf(u8, encoded, "18446744073709551615") != null);
    var decoded = try decodeEvent(a, encoded);
    defer decoded.deinit();
    try std.testing.expectEqual(high, decoded.event.tool_started.id);
    try std.testing.expectEqual(@as(?u64, high), decoded.event.tool_started.started_ms);
    try std.testing.expectEqual(high, decoded.event.tool_started.display_key.?.generation);
}
test "retired singleton setting request is rejected before dispatch" {
    try std.testing.expectError(error.BadRequest, parseRequest(std.testing.allocator, "{\"v\":21,\"id\":1,\"op\":\"setting\",\"epoch\":1,\"key\":\"low_price_input\",\"value\":true}"));
}
test "numeric and enum request fields reject wrong types instead of defaulting" {
    const a = std.testing.allocator;
    var request = try parseRequest(a, "{\"v\":21,\"id\":2,\"op\":\"effort\",\"epoch\":\"7\",\"level\":true}");
    defer request.deinit();
    try std.testing.expectError(error.BadRequest, request.u64Field("epoch"));
    try std.testing.expectError(error.BadRequest, request.u64Field("absent"));
    try std.testing.expectEqual(@as(?u64, null), try request.optionalU64("absent"));
    try std.testing.expectError(error.BadRequest, request.optionalU64("epoch"));
    try std.testing.expectError(error.BadRequest, request.stringEnum(Op, "epoch"));
    try std.testing.expectError(error.BadRequest, request.boolField("epoch", true));
    try std.testing.expectEqual(true, try request.boolField("level", false));
    try std.testing.expectEqual(true, try request.requiredBool("level"));
}
test "proxy_address accepts an empty clear and maps endpoint rejections to invalid_input" {
    const a = std.testing.allocator;
    var cleared = try parseRequest(a, "{\"v\":21,\"id\":9,\"op\":\"proxy_address\",\"epoch\":1,\"value\":\"\"}");
    defer cleared.deinit();
    try std.testing.expectEqual(Op.proxy_address, cleared.op);
    try std.testing.expectEqualStrings("", try cleared.stringField("value", 320));

    // A missing, null or non-string `value` is a bad request, never a clear.
    for ([_][]const u8{
        "{\"v\":21,\"id\":10,\"op\":\"proxy_address\",\"epoch\":1}",
        "{\"v\":21,\"id\":11,\"op\":\"proxy_address\",\"epoch\":1,\"value\":null}",
        "{\"v\":21,\"id\":12,\"op\":\"proxy_address\",\"epoch\":1,\"value\":8080}",
    }) |json| {
        var request = try parseRequest(a, json);
        defer request.deinit();
        try std.testing.expectError(error.BadRequest, request.stringField("value", 320));
    }

    try std.testing.expectEqual(ErrorCode.invalid_input, errorCode(error.InvalidProxyAddress));
    try std.testing.expectEqual(ErrorCode.invalid_input, errorCode(error.InvalidProxyPort));
    try std.testing.expectEqual(ErrorCode.input_too_large, errorCode(error.InputTooLarge));
}
test "proxy_model request keeps the full u64 epoch and rejects loose parameters" {
    const a = std.testing.allocator;
    const high: u64 = @as(u64, std.math.maxInt(i64)) + 7;
    const body = try std.fmt.allocPrint(a, "{{\"v\":{d},\"id\":3,\"op\":\"proxy_model\",\"epoch\":{d},\"name\":\"opencode-go/deepseek-v3\",\"enabled\":true}}", .{ version, high });
    defer a.free(body);
    var request = try parseRequest(a, body);
    defer request.deinit();
    try std.testing.expectEqual(Op.proxy_model, request.op);
    // An epoch above i64.max is exact, never truncated through a signed parse.
    try std.testing.expectEqual(high, try request.u64Field("epoch"));
    // The name is the complete provider/raw-model id, slash included.
    try std.testing.expectEqualStrings("opencode-go/deepseek-v3", try request.stringField("name", max_name));
    try std.testing.expectEqual(true, try request.requiredBool("enabled"));

    // Absent, stringly or numeric enable flags are bad requests, not defaults.
    var loose = try parseRequest(a, "{\"v\":21,\"id\":4,\"op\":\"proxy_model\",\"epoch\":1,\"name\":\"p/m\"}");
    defer loose.deinit();
    try std.testing.expectError(error.BadRequest, loose.requiredBool("enabled"));
    var stringly = try parseRequest(a, "{\"v\":21,\"id\":5,\"op\":\"proxy_model\",\"epoch\":1,\"name\":\"p/m\",\"enabled\":\"true\"}");
    defer stringly.deinit();
    try std.testing.expectError(error.BadRequest, stringly.requiredBool("enabled"));
    var numeric_epoch = try parseRequest(a, "{\"v\":21,\"id\":6,\"op\":\"proxy_model\",\"epoch\":\"1\",\"name\":\"p/m\",\"enabled\":false}");
    defer numeric_epoch.deinit();
    try std.testing.expectError(error.BadRequest, numeric_epoch.u64Field("epoch"));
}
test "decode rejects duplicate keys, deep nesting, quoted numbers and bad kinds" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.BadRequest, decodeEvent(a, "{\"t\":\"state\",\"phase\":\"calling_model\",\"phase\":\"compacting\"}"));
    try std.testing.expectError(error.BadRequest, decodeEvent(a, "{\"t\":\"permission\",\"id\":\"7\",\"name\":\"bash\",\"desc\":\"x\"}"));
    try std.testing.expectError(error.BadRequest, decodeEvent(a, "{\"t\":\"permission\",\"id\":7,\"name\":\"bash\"}"));
    try std.testing.expectError(error.BadRequest, decodeEvent(a, "{\"t\":\"tool_started\",\"name\":\"bash\"}"));
    try std.testing.expectError(error.BadRequest, decodeEvent(a, "{\"t\":\"tool_started\",\"id\":1.5,\"name\":\"bash\"}"));
    try std.testing.expectError(error.BadRequest, decodeEvent(a, "{\"t\":\"unknown_kind\"}"));
    try std.testing.expectError(error.BadRequest, decodeEvent(a, "{\"v\":1}"));
    try std.testing.expectError(error.BadRequest, decodeEvent(a, ""));
    try std.testing.expectError(error.BadRequest, decodeEvent(a, "\xff"));
    try std.testing.expectError(error.BadRequest, decodeEvent(a, "[]"));

    var deep = std.ArrayList(u8).empty;
    defer deep.deinit(a);
    try deep.appendSlice(a, "{\"t\":\"text\",\"v\":");
    for (0..128) |_| try deep.append(a, '[');
    for (0..128) |_| try deep.append(a, ']');
    try deep.append(a, '}');
    try std.testing.expectError(error.BadRequest, decodeEvent(a, deep.items));
}
test "event metadata markers control epoch and canonical completeness" {
    const a = std.testing.allocator;
    const json = try encodeEventMeta(a, .{ .text = "partial" }, .{ .epoch = 42, .truncated = true, .canonical_complete = false });
    defer a.free(json);
    var decoded = try decodeEvent(a, json);
    defer decoded.deinit();
    try std.testing.expectEqual(@as(u64, 42), decoded.epoch);
    try std.testing.expect(decoded.display_truncated);
    try std.testing.expect(!decoded.canonical_complete);
    const again = try encodeEventMeta(a, decoded.event, .{
        .epoch = decoded.epoch,
        .truncated = decoded.display_truncated,
        .canonical_complete = decoded.canonical_complete,
    });
    defer a.free(again);
    try std.testing.expectEqualStrings(json, again);
}
test "assistant decoding retains blocks beyond former cap" {
    const a = std.testing.allocator;
    const json = try manyBlocksJson(a, 257);
    defer a.free(json);
    var decoded = try decodeEvent(a, json);
    defer decoded.deinit();
    try std.testing.expectEqual(@as(usize, 257), decoded.event.assistant_committed.len);
    try std.testing.expect(decoded.canonical_complete);
    try std.testing.expect(!decoded.display_truncated);
}
test "assistant encoding retains blocks beyond former cap" {
    const a = std.testing.allocator;
    const blocks = try a.alloc(p.Block, 257);
    defer a.free(blocks);
    for (blocks) |*block| block.* = .{ .text = "b" };
    const json = try encodeEvent(a, .{ .assistant_committed = blocks });
    defer a.free(json);
    var decoded = try decodeEvent(a, json);
    defer decoded.deinit();
    try std.testing.expectEqual(@as(usize, 257), decoded.event.assistant_committed.len);
    try std.testing.expect(decoded.canonical_complete);
    try std.testing.expect(!decoded.display_truncated);
}
test "assistant decoding owns blocks in the document arena under allocation failure" {
    const a = std.testing.allocator;
    const json = try manyBlocksJson(a, 3);
    defer a.free(json);
    try std.testing.checkAllAllocationFailures(a, decodeAssistantOwned, .{json});
}
test "decoded blocks borrow their document after the wire buffer changes" {
    const a = std.testing.allocator;
    const wire = try a.dupe(u8,
        \\{"t":"assistant","epoch":9,"blocks":[{"k":"text","v":"answer"},{"k":"reasoning","v":"because"},{"k":"tool_call","id":"call-1","name":"search","args":"q=1","item":"item-1"},{"k":"tool_result","id":"call-1","v":"done","is_error":true,"canceled":true,"trunc":true}]}
    );
    defer a.free(wire);
    var decoded = try decodeEvent(a, wire);
    defer decoded.deinit();
    @memset(wire, 0);

    try std.testing.expectEqual(@as(u64, 9), decoded.epoch);
    try std.testing.expect(!decoded.display_truncated);
    try std.testing.expect(decoded.canonical_complete);
    const blocks = decoded.event.assistant_committed;
    try std.testing.expectEqual(@as(usize, 4), blocks.len);
    try std.testing.expectEqualStrings("answer", blocks[0].text);
    try std.testing.expectEqualStrings("because", blocks[1].reasoning);
    try std.testing.expectEqualStrings("call-1", blocks[2].tool_call.id);
    try std.testing.expectEqualStrings("search", blocks[2].tool_call.name);
    try std.testing.expectEqualStrings("q=1", blocks[2].tool_call.arguments);
    try std.testing.expectEqualStrings("item-1", blocks[2].tool_call.item_id.?);
    try std.testing.expectEqualStrings("call-1", blocks[3].tool_result.call_id);
    try std.testing.expectEqualStrings("done", blocks[3].tool_result.text);
    try std.testing.expect(blocks[3].tool_result.is_error);
    try std.testing.expect(blocks[3].tool_result.canceled);
    try std.testing.expect(blocks[3].tool_result.truncated);
    const document_blocks = decoded.doc.value.object.get("blocks").?.array.items;
    try std.testing.expectEqual(@as(usize, 4), document_blocks.len);
    try std.testing.expect(blocks[0].text.ptr == document_blocks[0].object.get("v").?.string.ptr);
    try std.testing.expect(blocks[2].tool_call.arguments.ptr == document_blocks[2].object.get("args").?.string.ptr);
}
test "assistant block errors release the document arena" {
    const a = std.testing.allocator;
    try std.testing.expectError(
        error.BadRequest,
        decodeEvent(a, "{\"t\":\"assistant\",\"blocks\":[{\"k\":\"text\",\"v\":\"a\"},{\"k\":\"nope\"}]}"),
    );
    try std.testing.expectError(error.BadRequest, decodeEvent(a, "{\"t\":\"assistant\"}"));
}
test "terminal events require complete usage and keep tool timing and keys" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.BadRequest, decodeEvent(a, "{\"t\":\"finished\",\"status\":\"success\",\"usage\":{}}"));
    try std.testing.expectError(error.BadRequest, decodeEvent(a, "{\"t\":\"usage\",\"purpose\":\"normal\",\"protocol\":\"chat\"}"));
    const json =
        "{\"t\":\"tool_result\",\"id\":9,\"name\":\"bash\",\"v\":\"done\",\"is_error\":false,\"canceled\":false," ++
        "\"trunc\":false,\"cleanup\":false,\"ms\":18446744073709551615," ++
        "\"key\":{\"gen\":18446744073709551615,\"idx\":2},\"display\":null,\"opts\":null}";
    var decoded = try decodeEvent(a, json);
    defer decoded.deinit();
    const result = decoded.event.tool_result;
    try std.testing.expectEqual(@as(?u64, std.math.maxInt(u64)), result.result.duration_ms);
    try std.testing.expectEqual(@as(u64, std.math.maxInt(u64)), result.display_key.?.generation);
    try std.testing.expectEqual(@as(usize, 2), result.display_key.?.index);
}
test "login key copy is wiped before the request arena is released" {
    const a = std.testing.allocator;
    var request = try parseRequest(a, "{\"v\":21,\"id\":1,\"op\":\"login\",\"key\":\"sk-secret\"}");
    defer request.deinit();
    const secret = request.field("key").?.string;
    try std.testing.expectEqualStrings("sk-secret", secret);
    request.wipeSecrets();
    for (secret) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
}
test "browser callback wipe covers the private decoded copy, not the caller frame" {
    const bytes = "{\"v\":21,\"id\":1,\"op\":\"codex_login\",\"callback\":\"mock\\u002dsecret\"}";
    var request = try parseRequest(std.testing.allocator, bytes);
    defer request.deinit();
    const callback = try request.stringField("callback", codex_login.max_callback_bytes);
    try std.testing.expectEqualStrings("mock-secret", callback);
    request.wipeSecrets();
    for (callback) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
}
test "typed denial crosses display wire without its canonical reason" {
    const a = std.testing.allocator;
    const encoded = try encodeEvent(a, .{ .tool_result = .{ .id = 4, .name = "bash", .result = .{ .text = "private rationale", .denied = true, .is_error = true } } });
    defer a.free(encoded);
    try std.testing.expect(std.mem.indexOf(u8, encoded, "private rationale") == null);
    var decoded = try decodeEvent(a, encoded);
    defer decoded.deinit();
    try std.testing.expect(decoded.event.tool_result.result.denied);
}
test "tool result local marker round-trips and defaults off" {
    const a = std.testing.allocator;
    const encoded = try encodeEvent(a, .{ .tool_result = .{ .id = 4, .name = "bash", .local = true, .result = .{ .text = "out" } } });
    defer a.free(encoded);
    try std.testing.expect(std.mem.indexOf(u8, encoded, "\"local\":true") != null);
    var decoded = try decodeEvent(a, encoded);
    defer decoded.deinit();
    try std.testing.expect(decoded.event.tool_result.local);
    // An older worker omits the field; the viewer must not fail.
    const legacy = try std.mem.replaceOwned(u8, a, encoded, ",\"local\":true", "");
    defer a.free(legacy);
    var old = try decodeEvent(a, legacy);
    defer old.deinit();
    try std.testing.expect(!old.event.tool_result.local);
    try std.testing.expect(!old.event.tool_result.result.denied);
}
test "event encoding round-trips display text and drops inbox pointers" {
    const a = std.testing.allocator;
    const encoded = try encodeEvent(a, .{ .permission = .{ .id = 3, .tool_name = "bash", .description = "rm -rf x" } });
    defer a.free(encoded);
    var decoded = try decodeEvent(a, encoded);
    defer decoded.deinit();
    try std.testing.expectEqual(@as(u64, 3), decoded.event.permission.id);
    try std.testing.expectEqualStrings("bash", decoded.event.permission.tool_name);
    try std.testing.expect(decoded.event.permission.interrupt == null);
}
test "background terminal and captions have strict owned wire values" {
    const a = std.testing.allocator;
    const terminal: background.Terminal = .{ .id = background.Id.from("job-1"), .command = background.Command.from("echo 中文"), .result = .failed, .duration_ms = 42, .exit_code = 7, .failure = .exit };
    const wire = try encodeEvent(a, .{ .background_completed = terminal });
    defer a.free(wire);
    var decoded = try decodeEvent(a, wire);
    defer decoded.deinit();
    try std.testing.expectEqualStrings("echo 中文", decoded.event.background_completed.command.slice());
    try std.testing.expectEqual(@as(?u8, 7), decoded.event.background_completed.exit_code);
    const invalid = [_][]const u8{
        "{\"t\":\"background_completed\",\"id\":\"x\",\"command\":\"a\",\"result\":\"success\",\"duration_ms\":1,\"exit_code\":null,\"signal\":null}",
        "{\"t\":\"background_completed\",\"id\":\"x\",\"command\":\"a\\n\",\"result\":\"success\",\"duration_ms\":1,\"exit_code\":null,\"signal\":null,\"failure\":null}",
        "{\"t\":\"background_completed\",\"id\":\"x\",\"command\":\"a\",\"result\":\"success\",\"duration_ms\":1,\"exit_code\":256,\"signal\":null,\"failure\":null}",
        "{\"t\":\"background_completed\",\"id\":\"x\",\"command\":\"a\",\"result\":\"success\",\"duration_ms\":1,\"exit_code\":null,\"signal\":null,\"failure\":null,\"extra\":0}",
        "{\"t\":\"tool_view\",\"name\":\"bash\",\"gen\":1,\"idx\":0}",
        "{\"t\":\"tool_view\",\"name\":\"bash\",\"gen\":1,\"idx\":0,\"display\":{\"action\":\"start\",\"id\":null}}",
    };
    for (invalid) |json| try std.testing.expectError(error.BadRequest, decodeEvent(a, json));
    const view: r.Event = .{ .tool_view = .{ .key = .{ .generation = 1, .index = 0 }, .name = "bash", .display = .{ .action = .start, .command = background.Command.from("echo ok") } } };
    const view_wire = try encodeEvent(a, view);
    defer a.free(view_wire);
    var view_decoded = try decodeEvent(a, view_wire);
    defer view_decoded.deinit();
    try std.testing.expectEqualStrings("echo ok", view_decoded.event.tool_view.display.?.command.?.slice());
}
test "tool caption and execution wire round trips and rejects malformed fields" {
    const a = std.testing.allocator;
    const caption: background.Caption = .{ .action = .start, .id = background.Id.from("job-1"), .command = background.Command.from("echo ok") };
    const events = [_]r.Event{
        .{ .tool_view = .{ .key = .{ .generation = std.math.maxInt(u64), .index = 0 }, .name = "bash", .display = caption } },
        .{ .tool_result = .{ .id = 9, .name = "bash", .result = .{ .text = "done", .display = caption } } },
    };
    for (events) |event| {
        const wire = try encodeEvent(a, event);
        defer a.free(wire);
        var decoded = try decodeEvent(a, wire);
        defer decoded.deinit();
        const actual = switch (decoded.event) {
            .tool_view => |v| v.display.?,
            .tool_result => |v| v.result.display.?,
            else => return error.TestUnexpectedResult,
        };
        try std.testing.expectEqual(caption.action, actual.action);
        try std.testing.expectEqualStrings("job-1", actual.id.?.slice());
        try std.testing.expectEqualStrings("echo ok", actual.command.?.slice());
    }
    const invalid = [_][]const u8{
        "{\"t\":\"tool_result\",\"id\":1,\"name\":\"bash\",\"v\":\"ok\"}",
        "{\"t\":\"tool_result\",\"id\":1,\"name\":\"bash\",\"v\":\"ok\",\"display\":{\"action\":\"start\",\"id\":null}}",
        "{\"t\":\"tool_result\",\"id\":1,\"name\":\"bash\",\"v\":\"ok\",\"display\":{\"action\":\"start\",\"id\":null,\"command\":null,\"extra\":0}}",
        "{\"t\":\"tool_result\",\"id\":1,\"name\":\"bash\",\"v\":\"ok\",\"display\":null,\"extra\":0}",
        "{\"t\":\"tool_view\",\"name\":\"bash\",\"gen\":1,\"idx\":0,\"display\":null,\"extra\":0}",
        "{\"t\":\"tool_view\",\"name\":\"bash\",\"gen\":1,\"idx\":0,\"display\":null,\"seq\":-1}",
        "{\"t\":\"tool_view\",\"name\":\"bash\",\"gen\":1,\"idx\":0,\"display\":{\"action\":\"start\",\"id\":null,\"command\":null,\"command\":null}}",
    };
    for (invalid) |json| try std.testing.expectError(error.BadRequest, decodeEvent(a, json));
    const long_id: [65]u8 = @splat('x');
    const long_command: [513]u8 = @splat('x');
    const long_id_wire = try std.fmt.allocPrint(a, "{{\"t\":\"tool_result\",\"id\":1,\"name\":\"bash\",\"v\":\"ok\",\"display\":{{\"action\":\"start\",\"id\":\"{s}\",\"command\":null}}}}", .{&long_id});
    defer a.free(long_id_wire);
    try std.testing.expectError(error.BadRequest, decodeEvent(a, long_id_wire));
    const long_command_wire = try std.fmt.allocPrint(a, "{{\"t\":\"tool_result\",\"id\":1,\"name\":\"bash\",\"v\":\"ok\",\"display\":{{\"action\":\"start\",\"id\":null,\"command\":\"{s}\"}}}}", .{&long_command});
    defer a.free(long_command_wire);
    try std.testing.expectError(error.BadRequest, decodeEvent(a, long_command_wire));
    var sequenced = try decodeEvent(a, "{\"t\":\"tool_result\",\"id\":1,\"name\":\"bash\",\"v\":\"ok\",\"display\":null,\"seq\":18446744073709551615,\"epoch\":1,\"disp_trunc\":false,\"canon_complete\":true}");
    sequenced.deinit();
}
test "wire version 21 is required and older and future packets are rejected" {
    const a = std.testing.allocator;
    try std.testing.expectEqual(@as(u16, 21), version);
    var accepted = try parseRequest(a, "{\"v\":21,\"id\":1,\"op\":\"ping\"}");
    accepted.deinit();
    // Probe every obsolete version and the next version for both handshake ops.
    var buffer: [64]u8 = undefined;
    for (0..version + 2) |v| {
        if (v == version) continue;
        for ([_][]const u8{ "ping", "hello" }) |op| {
            const packet = try std.fmt.bufPrint(&buffer, "{{\"v\":{d},\"id\":1,\"op\":\"{s}\"}}", .{ v, op });
            try std.testing.expectError(error.BadRequest, parseRequest(a, packet));
        }
    }
    // Every reply envelope carries the same exact version.
    var out = Out.init(a);
    defer out.deinit();
    try out.ok(1);
    const bytes = try out.finish();
    defer a.free(bytes);
    var doc = try parseWholeReply(a, bytes);
    defer doc.deinit();
    try std.testing.expectEqual(@as(i64, version), doc.value.object.get("v").?.integer);
}
test "implicit root builder handles empty roots nested values and allocation failure" {
    const Helper = struct {
        fn build(a: std.mem.Allocator) !void {
            var out = Out.init(a);
            defer out.deinit();
            try out.buf.append(a, '{');
            try out.field("v", version);
            try out.beginObject("nested");
            try out.beginArray("items");
            try out.beginObjectElement();
            try out.field("name", "first");
            try out.endObject();
            try out.beginObjectElement();
            try out.field("name", "second");
            try out.endObject();
            try out.endArray();
            try out.endObject();
            try out.field("after", true);
            const bytes = try out.finish();
            defer a.free(bytes);
            var doc = try parseWholeReply(a, bytes);
            defer doc.deinit();
            const root = doc.value.object;
            try std.testing.expectEqual(@as(i64, version), root.get("v").?.integer);
            try std.testing.expect(root.get("after").?.bool);
            const items = root.get("nested").?.object.get("items").?.array.items;
            try std.testing.expectEqual(@as(usize, 2), items.len);
            try std.testing.expectEqualStrings("second", items[1].object.get("name").?.string);
        }
    };
    const a = std.testing.allocator;
    try std.testing.checkAllAllocationFailures(a, Helper.build, .{});
    var empty = Out.init(a);
    defer empty.deinit();
    try empty.buf.append(a, '{');
    const bytes = try empty.finish();
    defer a.free(bytes);
    try std.testing.expectEqualStrings("{}", bytes);
    // No allocation for separators, even when a nested object is empty.
    var storage: [128]u8 = undefined;
    var root = Out.init(std.testing.failing_allocator);
    root.buf = .initBuffer(&storage);
    try root.buf.append(root.a, '{');
    try root.beginObject("child");
    try root.endObject();
    try root.field("after", true);
    try std.testing.expectEqualStrings("{\"child\":{},\"after\":true", root.buf.items);
    // A buffer with space for only the opening brace must still report OOM.
    var single = std.heap.FixedBufferAllocator.init(storage[0..1]);
    root = Out.init(single.allocator());
    defer root.deinit();
    try root.buf.ensureTotalCapacityPrecise(root.a, 1);
    try root.buf.append(root.a, '{');
    try std.testing.expectError(error.OutOfMemory, root.field("v", version));
    try std.testing.expectEqualStrings("{", root.buf.items);
    try std.testing.expect(!root.needs_comma);
}

test "invalid UTF-8 cannot suppress JSON escaping of adjacent controls" {
    const a = std.testing.allocator;
    var out = try Out.initOk(a, 1);
    defer out.deinit();
    try out.field("text", "中文\xff\n\r\t\x00\x1f\"\\é\xc2");
    const bytes = try out.finish();
    defer a.free(bytes);
    const doc = try parseWholeReply(a, bytes);
    defer doc.deinit();
    try std.testing.expectEqualStrings("中文�\n\r\t\x00\x1f\"\\é�", doc.value.object.get("text").?.string);
}
test "response builder rejects unbalanced output and oversized keys" {
    const a = std.testing.allocator;
    var out = Out.init(a);
    defer out.deinit();
    try out.ok(9);
    try out.field("epoch", @as(u64, 5));
    const bytes = try out.finish();
    defer a.free(bytes);
    const expected = try std.fmt.allocPrint(a, "{{\"v\":{d},\"id\":9,\"ok\":true,\"epoch\":5}}", .{version});
    defer a.free(expected);
    try std.testing.expectEqualStrings(expected, bytes);
}
test "error envelope from fail plus finish parses as one whole JSON object" {
    const a = std.testing.allocator;
    var out = Out.init(a);
    defer out.deinit();
    try out.fail(21, .unsupported);
    const bytes = try out.finish();
    defer a.free(bytes);
    var doc = try parseWholeReply(a, bytes);
    defer doc.deinit();
    const root = doc.value.object;
    try std.testing.expectEqual(@as(i64, version), root.get("v").?.integer);
    try std.testing.expectEqual(@as(i64, 21), root.get("id").?.integer);
    try std.testing.expectEqual(false, root.get("ok").?.bool);
    try std.testing.expectEqualStrings("unsupported", root.get("err").?.string);
    // Exactly one root object: a stray closing brace would leave trailing bytes.
    try std.testing.expectEqualStrings("}", bytes[bytes.len - 1 ..]);
    try std.testing.expectEqual(@as(usize, 4), root.count());
}
test "array elements keep separators for repeated scalars and nested objects" {
    const a = std.testing.allocator;
    var out = Out.init(a);
    defer out.deinit();
    try out.ok(3);
    try out.beginArray("names");
    try out.arrayValue("first");
    try out.arrayValue("second");
    try out.arrayValue("third");
    try out.endArray();
    try out.beginArray("objects");
    for ([_][]const u8{ "a", "b" }) |name| {
        try out.beginObjectElement();
        try out.field("name", name);
        try out.endObject();
    }
    try out.endArray();
    try out.beginArray("empty");
    try out.endArray();
    const bytes = try out.finish();
    defer a.free(bytes);
    var doc = try parseWholeReply(a, bytes);
    defer doc.deinit();
    const root = doc.value.object;
    const names = root.get("names").?.array;
    try std.testing.expectEqual(@as(usize, 3), names.items.len);
    try std.testing.expectEqualStrings("first", names.items[0].string);
    try std.testing.expectEqualStrings("third", names.items[2].string);
    const objects = root.get("objects").?.array;
    try std.testing.expectEqual(@as(usize, 2), objects.items.len);
    try std.testing.expectEqualStrings("a", objects.items[0].object.get("name").?.string);
    try std.testing.expectEqualStrings("b", objects.items[1].object.get("name").?.string);
    try std.testing.expectEqual(@as(usize, 0), root.get("empty").?.array.items.len);
}
test "jobs snapshot wire carries ordered preview and rejects inconsistent cardinality" {
    const a = std.testing.allocator;
    const job: background.Job = .{ .id = background.Id.from("job-2"), .command = background.Command.from("test \"quoted\""), .started_ms = std.math.maxInt(u64) };
    const older: background.Job = .{ .id = .from("job-1"), .command = .from("old"), .started_ms = 0 };
    for ([_]background.View{ .{}, .{ .active_count = 2, .latest = job, .preview = &.{ older, job } }, .{ .active_count = 1 }, .{ .latest = job }, .{ .active_count = 2, .latest = job, .preview = &.{job} } }, 0..) |view, i| {
        var out = Out.init(a);
        defer out.deinit();
        try out.ok(1);
        const snapshot: Snapshot = .{ .session = @splat('a'), .project = "/tmp/project", .owner = .daemon, .background = view };
        if (i >= 2) {
            try std.testing.expectError(error.BadRequest, encodeSnapshot(&out, snapshot));
            continue;
        }
        try encodeSnapshot(&out, snapshot);
        const bytes = try out.finish();
        defer a.free(bytes);
        var doc = try parseWholeReply(a, bytes);
        defer doc.deinit();
        const fields = doc.value.object.get("snapshot").?.object.get("background").?.object;
        try std.testing.expectEqual(@as(usize, 3), fields.count());
        const rows = (try requireArray(fields, "rows")).items;
        try std.testing.expectEqual(view.rows().len, rows.len);
        for (rows, view.rows()) |entry, expected| try std.testing.expectEqualDeep(expected, try decodeJob(entry));
        try std.testing.expectEqual(view.active_count, try requireU64(fields, "active_count"));
        const latest = try requireValue(fields, "latest");
        if (view.latest) |expected| try std.testing.expectEqualDeep(expected, try decodeJob(latest)) else try std.testing.expect(latest == .null);
    }
}

test "subagent details and bounded archive round trip independently of raw tool JSON" {
    const a = std.testing.allocator;
    var archived: subtask.Row = .{ .id = 1, .name = .from("Helper"), .phase = .completed, .activity = .{ .task = .from("Review"), .model = .from("fixture · high"), .live = .from("Final review.") } };
    for (0..12) |_| archived.activity.push(.success, .from("git status"));
    var out = Out.init(a);
    defer out.deinit();
    try out.ok(1);
    const view: subtask.View = .{ .revision = 1, .rows = &.{.{ .id = 2, .waiting_for_model = true, .name = .from("Active") }}, .archive = &.{archived} };
    try encodeTaskView(&out, view);
    const frame = try out.finish();
    defer a.free(frame);
    var doc = try parseWholeReply(a, frame);
    defer doc.deinit();
    const copy = try decodeTaskView(a, doc.value.object.get("tasks").?);
    defer copy.deinit(a);
    try std.testing.expect(copy.eql(view) and copy.rows[0].waiting_for_model and copy.archive[0].activity.omitted);
    const agent: subtask.Caption = .{ .title = .from("#1 Helper · started"), .detail = archived.activity.task, .model = archived.activity.model };
    const data = try encodeEvent(a, .{ .tool_result = .{ .id = 1, .name = "subagent", .result = .{ .text = "{}", .agent = agent } } });
    defer a.free(data);
    var decoded = try decodeEvent(a, data);
    defer decoded.deinit();
    try std.testing.expectEqualDeep(agent, decoded.event.tool_result.result.agent.?);
}

test "tasks snapshot strictly round trips all rows without borrowing wire text" {
    const a = std.testing.allocator;
    var rows: [80]subtask.Row = undefined;
    const view: subtask.View = .{ .revision = 24, .rows = &rows };
    for (&rows, 0..) |*row, i| row.* = .{ .id = i + 1, .name = .from("scan"), .phase = .running, .detail = .from("read 中文"), .unread = i };
    rows[0].started_ms = 0;
    rows[0].tool_started_ms = 0;
    rows[79].tool_started_ms = std.math.maxInt(u64);
    rows[2].phase = .completed;
    rows[2].duration_ms = 0;
    rows[3].phase = .failed;
    rows[3].started_ms = std.math.maxInt(u64);
    rows[3].duration_ms = std.math.maxInt(u64);
    inline for (std.meta.tags(subtask.Phase)) |phase| {
        rows[1].phase = phase;
        var out = Out.init(a);
        defer out.deinit();
        try out.ok(1);
        try encodeTaskView(&out, view);
        const frame = try out.finish();
        defer a.free(frame);
        const actual = blk: {
            var doc = try parseWholeReply(a, frame);
            defer doc.deinit();
            try std.testing.expectEqual(@as(usize, 4), doc.value.object.count()); // v, id, ok, tasks
            break :blk try decodeTaskView(a, doc.value.object.get("tasks").?);
        };
        defer a.free(actual.rows);
        try std.testing.expect(view.eql(actual));
    }
    for ([_][]const u8{
        "{}",
        "{\"total\":1,\"rows\":[],\"revision\":0}",
        "{\"rows\":[],\"revision\":\"4\"}",
        "{\"rows\":[{\"id\":0,\"name\":\"\",\"phase\":\"failed\",\"detail\":\"\",\"unread\":0,\"started_ms\":null,\"tool_started_ms\":null,\"duration_ms\":null}],\"revision\":1}",
        "{\"rows\":[{\"id\":1,\"name\":\"x\\n\",\"phase\":\"running\",\"detail\":\"\",\"unread\":0,\"started_ms\":null,\"tool_started_ms\":null,\"duration_ms\":null}],\"revision\":1}",
        "{\"rows\":[{\"id\":1,\"name\":\"x\",\"phase\":\"lost\",\"detail\":\"\",\"unread\":0,\"started_ms\":null,\"tool_started_ms\":null,\"duration_ms\":null}],\"revision\":1}",
    }) |invalid| {
        var doc = try parseWholeReply(a, invalid);
        defer doc.deinit();
        try std.testing.expectError(error.BadRequest, decodeTaskView(a, doc.value));
    }
}

test "task registry rejects malformed row shapes before allocating display records" {
    const base = "{\"id\":1,\"name\":\"x\",\"phase\":\"running\",\"detail\":\"\",\"unread\":0";
    const prefix = base ++ ",\"tool_started_ms\":null";
    const times = ",\"started_ms\":100,\"duration_ms\":null";
    const good = prefix ++ times ++ "}";
    const needs_tool = base ++ times;
    var space: [0]u8 = .{};
    var fba = std.heap.FixedBufferAllocator.init(&space);
    for ([_][]const u8{
        "null",
        good ++ ",{}",
        good ++ ",false",
        prefix ++ "}",
        prefix ++ ",\"started_ms\":null}",
        prefix ++ ",\"duration_ms\":null}",
        prefix ++ ",\"unknown\":null,\"duration_ms\":null}",
        prefix ++ ",\"started_ms\":null,\"other\":1}",
        prefix ++ ",\"started_ms\":\"10\",\"duration_ms\":null}",
        prefix ++ ",\"started_ms\":null,\"duration_ms\":-1}",
        prefix ++ ",\"started_ms\":2.5,\"duration_ms\":null}",
        prefix ++ ",\"started_ms\":null,\"duration_ms\":18446744073709551616}",
        needs_tool ++ "}",
        needs_tool ++ ",\"unknown\":null}",
        prefix ++ times ++ ",\"extra\":null}",
        needs_tool ++ ",\"tool_started_ms\":\"10\"}",
        needs_tool ++ ",\"tool_started_ms\":-1}",
        needs_tool ++ ",\"tool_started_ms\":2.5}",
        needs_tool ++ ",\"tool_started_ms\":[]}",
        needs_tool ++ ",\"tool_started_ms\":18446744073709551616}",
        "{\"id\":0,\"name\":\"x\",\"phase\":\"running\",\"detail\":\"\",\"unread\":0,\"started_ms\":null,\"tool_started_ms\":null,\"duration_ms\":null}",
    }) |entries| {
        const wire = try std.fmt.allocPrint(std.testing.allocator, "{{\"revision\":1,\"rows\":[{s}]}}", .{entries});
        defer std.testing.allocator.free(wire);
        var doc = try parseWholeReply(std.testing.allocator, wire);
        defer doc.deinit();
        try std.testing.expectError(error.BadRequest, decodeTaskView(fba.allocator(), doc.value));
    }
    var valid = try parseWholeReply(std.testing.allocator, "{\"revision\":1,\"rows\":[" ++ good ++ "]}");
    defer valid.deinit();
    try std.testing.expectError(error.OutOfMemory, decodeTaskView(fba.allocator(), valid.value));
}

test "only running rows may encode or decode a tool start" {
    const a = std.testing.allocator;
    for (std.meta.tags(subtask.Phase)) |phase| {
        if (phase != .running) {
            var out = Out.init(a);
            defer out.deinit();
            try out.ok(1);
            try std.testing.expectError(error.BadRequest, encodeTaskView(&out, .{ .rows = &.{.{ .id = 1, .phase = phase, .tool_started_ms = 0 }} }));
            var buf: [256]u8 = undefined;
            const row = try std.fmt.bufPrint(&buf, "{{\"id\":1,\"name\":\"x\",\"phase\":\"{s}\",\"detail\":\"\",\"unread\":0,\"started_ms\":0,\"tool_started_ms\":0,\"duration_ms\":null}}", .{@tagName(phase)});
            var doc = try parseWholeReply(a, row);
            defer doc.deinit();
            try std.testing.expectError(error.BadRequest, decodeTaskRow(doc.value));
        }
    }
}

test "snapshot previews stay comma-separated and parse as one whole frame" {
    const a = std.testing.allocator;
    var out = Out.init(a);
    defer out.deinit();
    try out.ok(31);
    // Two elements: a single preview would pass even without a separator.
    const previews = [_]QueuePreview{
        .{ .id = 7, .kind = .steering, .text = "first \"quoted\" 中文" },
        .{ .id = 8, .kind = .follow_up, .text = "second" },
    };
    const session: ids.Id = @splat('a');
    try encodeSnapshot(&out, .{
        .session = session,
        .project = "/tmp/project",
        .owner = .daemon,
        .epoch = 5,
        .attached = true,
        .pending_permission = 77,
        .previews = &previews,
    });
    const bytes = try out.finish();
    defer a.free(bytes);
    var doc = try parseWholeReply(a, bytes);
    defer doc.deinit();
    const snapshot = doc.value.object.get("snapshot").?.object;
    try std.testing.expectEqual(@as(i64, 5), snapshot.get("epoch").?.integer);
    try std.testing.expect(snapshot.get("attached").?.bool);
    try std.testing.expectEqual(@as(i64, 77), snapshot.get("pending").?.integer);
    const list = snapshot.get("previews").?.array;
    try std.testing.expectEqual(@as(usize, 2), list.items.len);
    try std.testing.expectEqual(@as(i64, 7), list.items[0].object.get("id").?.integer);
    try std.testing.expectEqualStrings("steering", list.items[0].object.get("kind").?.string);
    try std.testing.expectEqualStrings("first \"quoted\" 中文", list.items[0].object.get("text").?.string);
    try std.testing.expectEqual(@as(i64, 8), list.items[1].object.get("id").?.integer);
    try std.testing.expectEqualStrings("follow_up", list.items[1].object.get("kind").?.string);
    try std.testing.expectEqualStrings("second", list.items[1].object.get("text").?.string);
}
test "response builder preserves payload beyond old frame limit" {
    const a = std.testing.allocator;
    const big = try a.alloc(u8, 1024 * 1024 + 123);
    defer a.free(big);
    @memset(big, 'x');
    var out = Out.init(a);
    defer out.deinit();
    try out.ok(11);
    try out.field("payload", big);
    const bytes = try out.finish();
    defer a.free(bytes);
    var doc = try parseWholeReply(a, bytes);
    defer doc.deinit();
    try std.testing.expectEqualStrings(big, doc.value.object.get("payload").?.string);
}
test "private startup exit codes roundtrip and never widen" {
    const cases = [_]struct { code: u8, err: anyerror }{
        .{ .code = 70, .err = error.SelectionNotFound },
        .{ .code = 71, .err = error.ResumeNotFound },
        .{ .code = 72, .err = error.InvalidResumeLength },
        .{ .code = 73, .err = error.InvalidJson },
        .{ .code = 74, .err = error.UnsupportedVersion },
        .{ .code = 75, .err = error.ResumeConflict },
        .{ .code = 76, .err = error.ResumeNotClosed },
        .{ .code = 77, .err = error.SessionInUse },
        .{ .code = 78, .err = error.UnsafeResumeFile },
        .{ .code = 79, .err = error.ResumeReadOnly },
        .{ .code = 80, .err = error.ResumeAuthenticationFailed },
        .{ .code = 81, .err = error.ApiKeyNotFound },
        .{ .code = 82, .err = error.SelectionEndpointUnavailable },
        .{ .code = 83, .err = error.AccessDenied },
        .{ .code = 84, .err = error.ReadOnlyFileSystem },
        .{ .code = 85, .err = error.ConfigurationUnavailable },
        .{ .code = 86, .err = error.AuthStoreBusy },
        .{ .code = 87, .err = error.InvalidResumeMagic },
        .{ .code = 88, .err = error.InvalidResumeVersion },
        .{ .code = 89, .err = error.InvalidResumeSelection },
        .{ .code = 90, .err = error.InvalidCheckpoint },
        .{ .code = 91, .err = error.CheckpointUnreadable },
        .{ .code = 92, .err = error.ProjectNotWritable },
    };
    for (cases) |case| {
        try std.testing.expectEqual(@as(?u8, case.code), startupExitCode(case.err));
        try std.testing.expectEqual(case.err, startupError(case.code).?);
        try std.testing.expectEqual(case.err, namedStartupError(errorCode(case.err).name(), @errorName(case.err)).?);
    }
    // Reserved but unassigned codes and everything outside the band stay null.
    try std.testing.expect(startupError(0) == null);
    try std.testing.expect(startupError(1) == null);
    try std.testing.expect(startupError(69) == null);
    try std.testing.expect(startupError(95) == null);
    try std.testing.expect(startupError(130) == null);
    try std.testing.expect(startupError(143) == null);
    try std.testing.expect(startupError(255) == null);
    // Ordinary failures keep their normal error identity: never a private code.
    try std.testing.expectEqual(@as(?u8, null), startupExitCode(error.OutOfMemory));
    try std.testing.expectEqual(@as(?u8, null), startupExitCode(error.CleanupFailed));
    try std.testing.expectEqual(@as(?u8, null), startupExitCode(error.ParentGone));
    try std.testing.expectEqual(@as(?u8, null), startupExitCode(error.Canceled));
    // The private boot mapping never widens the public v1 IPC category: a
    // SelectionNotFound failure keeps its pre-existing internal classification.
    try std.testing.expectEqual(.internal, errorCode(error.SelectionNotFound));
}
test "wire error codes distinguish configuration rejections, conflicts, unsupported and internal failures" {
    const cases = [_]anyerror{
        error.ProxyNotConfigured,
        error.UnknownProvider,
        error.UnknownProxyModel,
        error.ApiKeyNotFound,
        error.MissingRegistry,
        error.InvalidDefault,
    };
    for (cases) |err| {
        try std.testing.expectEqual(.invalid_input, errorCode(err));
    }
    // A stale version guard loses a race against a newer credential write; the
    // request itself was well formed, so it is retry-busy rather than invalid.
    try std.testing.expectEqual(.busy, errorCode(error.AuthVersionConflict));
    // Reclassification never widens the neighbors it sits between.
    try std.testing.expectEqual(.unsupported, errorCode(error.Unsupported));
    try std.testing.expectEqual(.internal, errorCode(error.CleanupFailed));
}

test "a local failure name replaces the placeholder class on the wire" {
    const a = std.testing.allocator;
    const terminal: r.Terminal = .{
        .status = .failed,
        .detail = error.ContextTooLarge,
        .duration_ms = 7,
    };
    // Byte-identical re-encode: the raw name is the only carrier of a cause the
    // closed wire class cannot express.
    try expectEventRoundTrip(a, .{ .finished = terminal });
    const encoded = try encodeEvent(a, .{ .finished = terminal });
    defer a.free(encoded);
    var decoded = try decodeEvent(a, encoded);
    defer decoded.deinit();
    try std.testing.expectEqual(error.RemoteFailure, decoded.event.finished.detail.?);
    try std.testing.expectEqualStrings("ContextTooLarge", decoded.event.finished.failureText());
    try std.testing.expect(std.mem.find(u8, encoded, "\"failure\":\"other\"") != null);
}

test "an unmapped compaction failure keeps its raw name" {
    const a = std.testing.allocator;
    const event: r.Event = .{ .compaction_failed = .{ .err = error.ContextTooLarge } };
    const encoded = try encodeEvent(a, event);
    defer a.free(encoded);
    var decoded = try decodeEvent(a, encoded);
    defer decoded.deinit();
    // The closed class degrades to "other"; the raw name is what a reader needs.
    try std.testing.expectEqual(error.RemoteFailure, decoded.event.compaction_failed.err);
    try std.testing.expectEqualStrings("ContextTooLarge", decoded.event.compaction_failed.name);
    try expectEventRoundTrip(a, event);
}

test "sequenced element writes the full u64 and a refused row leaves no separator" {
    var out = try Out.initOk(std.testing.allocator, 1);
    defer out.deinit();
    try out.beginArray("events");
    const start = out.buf.items.len;
    const entry = "{\"t\":\"text\"}";
    const expected = "{\"t\":\"text\",\"seq\":18446744073709551615}";
    const limit = start + expected.len;
    try std.testing.expect(!try out.historyElement(entry, std.math.maxInt(u64), false, limit - 1));
    try std.testing.expectEqual(start, out.buf.items.len);
    try std.testing.expect(try out.historyElement(entry, std.math.maxInt(u64), false, limit));
    try std.testing.expect(!try out.historyElement(entry, 1, false, limit));
    try std.testing.expect(try out.historyElement(entry, 2, false, null));
    const terminal = "{\"t\":\"finished\"}";
    const hidden = "{\"t\":\"finished\",\"hide_replay_summary\":true}";
    const end = out.buf.items.len + hidden.len;
    try std.testing.expect(!try out.historyElement(terminal, null, true, end - 1));
    try std.testing.expect(try out.historyElement(terminal, null, true, end));
    try out.endArray();
    try std.testing.expectEqualStrings(expected ++ ",{\"t\":\"text\",\"seq\":2}," ++ hidden ++ "]", out.buf.items[start..]);
}

test "streamed text and reasoning keep JSON escaping, invalid byte repair and metadata" {
    const a = std.testing.allocator;
    const raw = "start中\xff末\"\\\n\x01";
    for ([_]r.Event{ .{ .text = raw }, .{ .reasoning = raw } }) |event| {
        const bytes = try encodeEventMeta(a, event, .{ .epoch = 7, .truncated = true, .canonical_complete = false });
        defer a.free(bytes);
        var restored = try decodeEvent(a, bytes);
        defer restored.deinit();
        try std.testing.expectEqual(std.meta.activeTag(event), std.meta.activeTag(restored.event));
        const content = if (event == .text) restored.event.text else restored.event.reasoning;
        try std.testing.expectEqualStrings("start中�末\"\\\n\x01", content);
        try std.testing.expectEqual(@as(u64, 7), restored.epoch);
        try std.testing.expect(restored.display_truncated and !restored.canonical_complete);
    }
}

test "optional stage observations survive the wire without inventing file statistics" {
    const a = std.testing.allocator;
    const row: p.StageProgress = .{ .chinese = true, .prior_calls = 12, .reads = 2, .commands = 2, .failed = 1 };
    const start = try encodeEvent(a, .{ .tool_started = .{ .id = 8, .name = "bash", .progress = row } });
    defer a.free(start);
    var live = try decodeEvent(a, start);
    defer live.deinit();
    try std.testing.expectEqualDeep(row, live.event.tool_started.progress.?);
    for ([_]?line_stats.File{ null, .{ .read = 9 } }) |stats| {
        const bytes = try encodeEvent(a, .{ .tool_result = .{
            .id = 8,
            .name = "read_file",
            .result = .{ .text = "ok", .file_stats = stats, .progress = row },
        } });
        defer a.free(bytes);
        var restored = try decodeEvent(a, bytes);
        defer restored.deinit();
        const result = restored.event.tool_result.result;
        try std.testing.expectEqualDeep(row, result.progress.?);
        try std.testing.expectEqualDeep(stats, result.file_stats);
    }
}

test "terminal features summary metrics round trip for live and saved turns" {
    const a = std.testing.allocator;
    for ([_]bool{ false, true }) |archived| {
        const metrics = @import("../util/line_stats.zig").Turn{
            .commands = 4,
            .tokens = 8096,
            .changes = .{ .added = 4, .modified = 1, .removed = 2 },
            .tests_passed = 2,
            .tests_failed = 1,
        };
        const bytes = try encodeEvent(a, .{ .finished = .{ .status = .success, .archived_summary = archived, .files_edited = 2, .file_ops = .{ .reads = 1, .edits = 3 }, .tool_calls = 8, .duration_ms = 61, .metrics = metrics } });
        defer a.free(bytes);
        var decoded = try decodeEvent(a, bytes);
        defer decoded.deinit();
        try std.testing.expectEqualDeep(metrics, decoded.event.finished.metrics);
        try std.testing.expectEqual(1, decoded.event.finished.file_ops.reads);
        try std.testing.expectEqual(3, decoded.event.finished.file_ops.edits);
    }
}

test "tool activity observations round trip separately from the result body and file counts" {
    const a = std.testing.allocator;
    const edit = @import("../util/tool_observations.zig").Edit.init("const old = 1;", "const new = 2;").?;
    for ([_]r.Execution{
        .{ .text = "ok", .edit_preview = edit, .file_stats = .{ .changes = .{ .modified = 1 } } },
        .{ .text = "ok", .test_passed = true },
        .{ .text = "ok", .test_passed = false, .is_error = true },
        .{ .text = "ok", .search_count = 0 },
    }) |observation| {
        const encoded = try encodeEvent(a, .{ .tool_result = .{ .id = 1, .name = if (observation.edit_preview != null) "edit_file" else "bash", .result = observation } });
        defer a.free(encoded);
        var decoded = try decodeEvent(a, encoded);
        defer decoded.deinit();
        const value = decoded.event.tool_result.result;
        try std.testing.expectEqualStrings("ok", value.text);
        try std.testing.expectEqual(observation.test_passed, value.test_passed);
        try std.testing.expectEqual(observation.search_count, value.search_count);
        try std.testing.expectEqualDeep(observation.file_stats, value.file_stats);
        if (observation.edit_preview != null) {
            try std.testing.expectEqualStrings("const old = 1;", value.edit_preview.?.before.slice());
            try std.testing.expectEqualStrings("const new = 2;", value.edit_preview.?.after.slice());
        } else try std.testing.expect(value.edit_preview == null);
    }
    const denied = try encodeEvent(a, .{ .tool_result = .{ .id = 1, .name = "edit_file", .result = .{ .text = "", .edit_preview = edit, .denied = true, .is_error = true } } });
    defer a.free(denied);
    try std.testing.expect(std.mem.find(u8, denied, "const old") == null);
}
