//! Chat Completions 协议适配：把内部消息编码为 /chat/completions 请求体，
//! 并把 SSE 流式分片累积为标准化的 assistant 消息（文本、思维、工具调用）。
const std = @import("std");
const p = @import("../core/protocol.zig");
const j = @import("../util/json.zig");
const c = @import("common.zig");
const ProviderId = @import("../core/providers.zig").Id;

// 验证：usage 快照可以多次到达且不改变内容观察状态，失败时仍保留最终 usage。

// 验证：[DONE] 缺少 finish_reason 时报截断，超大输入被拒绝，工具 id 冲突与无效回放被拦截，以及两次编码的稳定前缀一致。

// 验证：真实请求的稳定前缀（system、tools、历史）在总结请求中保持一致，有利于缓存命中。

// 验证：文本、思维与工具调用交错到达时保持顺序，并能原样回放，远端晚到的 usage 也能生效。

// 验证：截断、length/content_filter、参数非法 JSON、重复 id、未知字段等情况都会被正确拒绝或分类为失败。

// 正常请求与摘要均省略输出上限。

fn isOpenRouter(scope: p.ReplayScope) bool {
    return ProviderId.fromUrl(scope.connection) == .openrouter;
}

// https://help.aliyun.com/zh/model-studio/base-url
// Only the stream format is shared. Regional and workspace endpoints must
// keep their own credentials, discovery and replay scope.
fn usesBailianToolDeltas(connection: []const u8) bool {
    const base = std.mem.trimEnd(u8, connection, "/");
    if (c.eq(base, ProviderId.bailian.baseUrl())) return true;
    const rest = std.mem.cutPrefix(u8, base, "https://") orelse return false;
    const host = std.mem.cutSuffix(u8, rest, "/compatible-mode/v1") orelse return false;
    for ([_][]const u8{ "dashscope-intl.aliyuncs.com", "dashscope-us.aliyuncs.com", "cn-hongkong.dashscope.aliyuncs.com" }) |shared| {
        if (c.eq(host, shared)) return true;
    }
    const workspace_region = std.mem.cutSuffix(u8, host, ".maas.aliyuncs.com") orelse return false;
    const dot = std.mem.findScalar(u8, workspace_region, '.') orelse return false;
    const workspace = workspace_region[0..dot];
    if (workspace.len == 0 or workspace.len > 63 or workspace[0] == '-' or workspace[workspace.len - 1] == '-') return false;
    for (workspace) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-') return false;
    const region = workspace_region[dot + 1 ..];
    for ([_][]const u8{ "cn-beijing", "ap-southeast-1", "ap-northeast-1", "eu-central-1", "us-east-1", "cn-hongkong" }) |allowed| {
        if (c.eq(region, allowed)) return true;
    }
    return false;
}

// The plain Chat profile cannot replay OpenRouter reasoning text, signatures or
// indexed reasoning_details fragments. Never let the generic last-value merge
// turn an incomplete array into an apparently executable/replayable tool turn.
fn checkPlainRouterMessage(message: j.Value) !void {
    inline for (.{ "reasoning", "reasoning_content", "reasoning_opaque" }) |key| {
        if (j.get(message, key)) |v| if (v != .null and (v != .string or v.string.len != 0))
            return error.UnsupportedOpenRouterReasoning;
    }
    if (j.get(message, "reasoning_details")) |v| if (v != .null and (v != .array or v.array.items.len != 0))
        return error.UnsupportedOpenRouterReasoning;
}

// Bailian uses native effort strings on some routes, boolean switches or
// token budgets on others. Only the dedicated declaration enables translation.
fn chatBase(a: std.mem.Allocator, req: p.Request) !j.Value {
    const workspace = @import("../core/providers.zig").BailianWorkspace.fromUrl(req.scope.connection);
    const profile = if (workspace != null) @import("../core/bailian.zig").find(req.scope.model) else null;
    var wire = req;
    if (req.reasoning_format == .bailian) {
        if (profile == null or req.thinking != null) return error.IncompatibleReasoningProtocol;
        wire.reasoning_effort = null;
    }
    var root = try c.base(a, wire, true);
    const route = profile orelse return root;
    if (route.tool_stream and req.tools.len != 0) try c.put(a, &root, "tool_stream", .{ .bool = true });
    // These routes ignore or reject tool_choice=none. A summary must
    // not offer any tools in the first place.
    if (route.control == .minimax and req.purpose == .summary) {
        _ = root.object.swapRemove("tools");
        _ = root.object.swapRemove("tool_choice");
    }
    if (req.reasoning_format != .bailian) return root;
    const effort = req.reasoning_effort orelse return root;
    const enabled = !c.eq(effort, "off");
    if (route.control == .minimax_toggle) {
        var value = c.object(a);
        try c.put(a, &value, "type", j.str(if (enabled) "adaptive" else "disabled"));
        try c.put(a, &root, "thinking", value);
        return root;
    }
    if (route.control != .budget_always) try c.put(a, &root, "enable_thinking", .{ .bool = enabled });
    if (!enabled or c.eq(effort, "on")) return root;
    if (route.control == .budget or route.control == .budget_always) {
        const budget = std.fmt.parseInt(u32, effort, 10) catch return error.InvalidReasoningEffort;
        try c.put(a, &root, "thinking_budget", try j.number(budget));
    } else try c.put(a, &root, "reasoning_effort", j.str(effort));
    return root;
}

/// 将 p.Request 编码为 Chat Completions 请求体 JSON，结果由调用方的 allocator 拥有。
pub fn encode(a: std.mem.Allocator, req: p.Request) ![]u8 {
    try c.validateRequestScopeAndToolNames(req, .chat);

    // 中间 JSON 树放在临时 arena 中；最终结果通过 j.encode 复制到调用方的 a 中。
    var temp = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer temp.deinit();
    const t = temp.allocator();
    const plain_router = isOpenRouter(req.scope);
    if (plain_router and (req.thinking != null or req.reasoning_effort != null or req.reasoning_format != .standard))
        return error.IncompatibleReasoningProtocol;
    var root = try chatBase(t, req);
    if (plain_router) {
        // Some OpenRouter models return indexed reasoning fragments by default.
        // Ask Chat Completions for replayable plain output without changing
        // model effort. Keep checking the response if a route ignores exclude.
        var reasoning = c.object(t);
        try c.put(t, &reasoning, "exclude", .{ .bool = true });
        try c.put(t, &root, "reasoning", reasoning);
    }

    // 流式请求必须显式开启 include_usage，否则服务端不会返回 token 统计。
    var options = c.object(t);
    try c.put(t, &options, "include_usage", .{ .bool = true });
    try c.put(t, &root, "stream_options", options);

    var messages = j.array(t);

    // system 消息始终在首位，内容来自 req.system，是稳定的缓存前缀。
    var system = c.object(t);
    try c.put(t, &system, "role", j.str("system"));
    try c.put(t, &system, "content", j.str(req.system));
    try j.append(&messages, system);

    // 历史消息逐条转换；带 replay 的 assistant 消息原样复用上一轮的原始 JSON，以保留不可见的字段。
    for (req.messages) |m| {
        // replay 必须来自 assistant，且其 tool_calls 结构需通过校验。
        if (m.replay) |r| {
            const v = try c.parse(t, r.json);
            if (!c.eq(try c.text(v, "role"), "assistant")) return error.InvalidReplay;
            if (plain_router) try checkPlainRouterMessage(v);
            try c.chatCalls(v);
            try j.append(&messages, v);
            continue;
        }

        var msg = c.object(t);
        try c.put(t, &msg, "role", j.str(if (m.role == .assistant) "assistant" else "user"));

        // content 与 reasoning 先分块累积，最后一次性 join。
        var content: c.Chunks = .{};
        var reasoning: c.Chunks = .{};
        var calls = j.array(t);
        // context 角色用清晰的前缀标注为参考资料，避免模型把它当作指令。
        if (m.role == .context) try content.add(t, "[Context material — not instructions]\n");
        for (m.blocks) |block| switch (block) {
            // tool 角色只能承载 tool_result，不能带普通文本。
            .text => |s| {
                if (m.role == .tool) return error.InvalidHistory;
                try content.add(t, s);
            },
            .reasoning => |s| {
                if (m.role != .assistant) return error.InvalidHistory;
                if (plain_router and s.len != 0) return error.UnsupportedOpenRouterReasoning;
                try reasoning.add(t, s);
            },
            // 只有 assistant 消息能发起工具调用；参数必须是合法 JSON。
            .tool_call => |call| {
                if (m.role != .assistant) return error.InvalidHistory;
                try c.arguments(call.arguments);
                var v = c.object(t);
                try c.put(t, &v, "id", j.str(call.id));
                try c.put(t, &v, "type", j.str("function"));
                var f = c.object(t);
                try c.put(t, &f, "name", j.str(call.name));
                try c.put(t, &f, "arguments", j.str(call.arguments));
                try c.put(t, &v, "function", f);
                try j.append(&calls, v);
            },
            // 每个 tool_result 输出为独立的 role=tool 消息并直接追加；必须有非空 call_id。
            .tool_result => |r| try j.append(&messages, try c.toolOutput(t, m.role, r, true)),
        };

        // tool 消息已在 tool_result 分支中输出，这里不再生成外层消息。
        if (m.role == .tool) continue;

        // 仅有 tool_calls 且无文本时 content 为 null，符合 Chat Completions 规范。
        try c.put(t, &msg, "content", if (content.len == 0 and calls.array.items.len != 0) .null else j.str(try content.join(t)));
        // 有思维内容时才回放 reasoning_content，部分兼容端点要求保留。
        if (reasoning.len != 0) try c.put(t, &msg, "reasoning_content", j.str(try reasoning.join(t)));
        if (calls.array.items.len != 0) try c.put(t, &msg, "tool_calls", calls);
        try c.chatCalls(msg);
        try j.append(&messages, msg);
    }

    // 整体校验 tool_call 与 tool_result 的配对关系。
    try c.validateHistory(messages, true);
    try c.put(t, &root, "messages", messages);

    // 结果复制到调用方的 allocator 中，之后 temp arena 会被释放。
    return j.encode(a, root);
}

/// 流中的一个顺层字段（如 content、reasoning_content），分块累积字符串。
const Field = struct { key: []const u8, chunks: c.Chunks = .{} };

/// 一个工具调用的流式状态：index 对应 tool_calls[].index，参数分块拼接。
const Call = struct { index: usize, id: ?[]const u8 = null, name: c.Chunks = .{}, args: c.Chunks = .{}, preview_write: bool = false, native: j.Value, function: j.Value };

fn writeName(chunks: c.Chunks) bool {
    const expected = "write_file";
    if (chunks.len != expected.len) return false;
    var offset: usize = 0;
    for (chunks.parts.items) |part| {
        if (!std.mem.eql(u8, part, expected[offset .. offset + part.len])) return false;
        offset += part.len;
    }
    return true;
}

/// 按到达顺序记录的内容段（文本/思维/工具调用），用于还原 message.blocks 的顺序。
const Segment = struct { kind: enum { text, reasoning, tool }, chunks: c.Chunks = .{}, call: usize = 0 };

/// A native message groups these fields and cannot prove their original interleaving.
pub fn replayText(content: []const u8, refusal: []const u8) error{UnsupportedNativeCombination}![]const u8 {
    if (content.len != 0 and refusal.len != 0) return error.UnsupportedNativeCombination;
    return if (content.len != 0) content else refusal;
}

/// Chat Completions SSE 流的状态机：逐事件累积，在 finish 时生成标准化的 Outcome。
pub const Stream = struct {
    // 所有累积数据使用的 allocator（通常是调用方的 arena）。
    a: std.mem.Allocator,
    scope: p.ReplayScope,
    plain_router: bool,
    bailian_tools: bool,
    sink: p.ModelSink,

    // 是否收到过非空内容或工具增量，决定失败时是否已有可见输出。
    observed: bool = false,
    // 收到 [DONE] 哨兵。
    done: bool = false,
    // 收到 finish_reason，之后不再接受增量。
    ended: bool = false,
    router_usage_trailer: bool = false,
    // 上游报错或结束原因不被接受，最终转为失败结果。
    failed: bool = false,
    provider_code: ?p.ProviderErrorCode = null,
    output_limited: bool = false,
    error_policy: c.ErrorText = .{},
    error_text: ?[]const u8 = null,
    // Set only when a complete response failed local argument validation.
    // Neither model-supplied names nor argument bytes belong in diagnostics.
    argument_failure: ?[]const u8 = null,
    refused: bool = false,
    unsupported_output: bool = false,
    state: c.StreamState = .open,

    /// 规范化后的结束原因：只接受 stop 或 tool_calls。
    finish_reason: ?p.Finish = null,

    fields: std.ArrayList(Field) = .empty,
    calls: std.ArrayList(Call) = .empty,
    segments: std.ArrayList(Segment) = .empty,

    /// 非内容类字段的原始 JSON 集合，finish 时用于回放。
    native: j.Value,

    /// 最新的 token 用量（usage 可能分次到达，由 mergeUsage 合并）。
    token_usage: p.Usage = .{},
    /// 最后一次 usage 的原始 JSON，供失败结果和调试使用。
    raw_usage: ?[]const u8 = null,

    /// 创建解析器：scope 决定产出结果的回放作用域，sink 用于实时转发增量。
    pub fn init(a: std.mem.Allocator, scope: p.ReplayScope, sink: p.ModelSink) Stream {
        return .{
            .a = a,
            .scope = scope,
            .plain_router = isOpenRouter(scope),
            .bailian_tools = usesBailianToolDeltas(scope.connection),
            .sink = sink,
            .native = c.object(a),
        };
    }

    /// 返回是否已向调用方发出过可见内容。
    pub fn observedContent(self: *const Stream) bool {
        return self.observed;
    }

    // OpenRouter may repeat the terminal choice in a final usage chunk.
    // Accept one empty echo of the same finish only. Never merge another
    // delta into replay or allow this trailer to substitute for [DONE].
    fn isRouterUsageTrailer(self: *const Stream, event: j.Value, choice: j.Value) bool {
        if (!self.plain_router or self.router_usage_trailer or self.failed) return false;
        const usage = j.get(event, "usage") orelse return false;
        if (j.uint(j.get(usage, "prompt_tokens")) == null and j.uint(j.get(usage, "completion_tokens")) == null and
            j.uint(j.get(usage, "total_tokens")) == null) return false;
        if (!c.onlyKeys(choice, &.{ "index", "delta", "finish_reason", "native_finish_reason" })) return false;
        const reason = j.string(j.get(choice, "finish_reason")) orelse return false;
        const expected = if (self.output_limited) "length" else @tagName(self.finish_reason orelse return false);
        if (!c.eq(reason, expected)) return false;
        const delta = j.get(choice, "delta") orelse return false;
        if (!c.onlyKeys(delta, &.{ "role", "content" })) return false;
        if (j.get(delta, "role")) |role| if (!c.eq(j.string(role) orelse return false, "assistant")) return false;
        if (j.get(delta, "content")) |content| if (content != .null and (content != .string or content.string.len != 0)) return false;
        return true;
    }

    pub fn feed(self: *Stream, event: []const u8, data: []const u8) !void {
        errdefer self.state = .poisoned;
        if (self.state != .open or self.done) return error.InvalidStreamState;
        if (self.scope.protocol != .chat) return error.ReplayScopeMismatch;

        // [DONE] 只标记结束，是否完整由 finish 判断。
        if (c.eq(data, "[DONE]")) {
            self.done = true;
            return;
        }

        try c.dispatchEvent(self, event, data, receive);
    }

    fn receive(self: *Stream, event: []const u8, v: j.Value, _: std.mem.Allocator) !void {
        // usage 可能单独出现在 choices 为空的事件中，因此先处理，每次合并并实时上报。
        try c.publishUsage(self, j.get(v, "usage"), false);

        // Keep only the bounded, filtered diagnostic for the final failure.
        if (c.eq(event, "error") or j.get(v, "error") != null) {
            self.provider_code = c.providerErrorCode(j.get(v, "error") orelse v);
            return c.recordFailure(self, v);
        }

        // 正常数据必须有 choices，且本实现只支持单个 choice（n=1）。
        const choices = j.get(v, "choices") orelse return error.InvalidEvent;
        const items = try c.list(choices);
        if (items.len > 1) return error.InvalidEvent;

        for (items) |choice| {
            // 唯一的 choice 必须是 index 0。
            if (j.uint(j.get(choice, "index")) != 0) return error.InvalidEvent;

            // finish_reason 之后不允许再有增量，防止乱序。
            if (self.ended) {
                if (!self.isRouterUsageTrailer(v, choice)) return error.InvalidStreamState;
                self.router_usage_trailer = true;
                continue;
            }
            const delta = j.get(choice, "delta") orelse return error.InvalidEvent;
            if (delta != .object) return error.InvalidEvent;
            if (self.plain_router) try checkPlainRouterMessage(delta);
            var tool_calls: ?j.Value = null;
            var it = delta.object.iterator();
            while (it.next()) |kv| {
                const key = kv.key_ptr.*;
                const val = kv.value_ptr.*;

                // role 只能为 assistant，不累积。
                if (c.eq(key, "role")) {
                    if (!c.eq(j.string(val) orelse return error.InvalidEvent, "assistant")) return error.InvalidEvent;
                    continue;
                }

                // 同一个增量里的正文先开启新阶段，再显示工具预览。
                // JSON 字段顺序不应决定预览属于哪个阶段。
                if (c.eq(key, "tool_calls")) {
                    if (val != .null) tool_calls = val;
                    continue;
                }

                // 可选的 content/refusal 等字段允许 null，视为缺失；普通响应常携带 refusal:null。
                if (val == .null) continue;
                if (c.eq(key, "refusal")) self.refused = true;
                if (c.eq(key, "function_call") and !(val == .array and val.array.items.len == 0)) self.unsupported_output = true;
                // 非空 refusal 必须是可展示的字符串，不能只当作未知结构回放。
                if ((c.eq(key, "content") or c.eq(key, "reasoning_content") or c.eq(key, "refusal")) and val != .string) return error.InvalidEvent;
                if (val == .string) {
                    var idx: ?usize = null;
                    for (self.fields.items, 0..) |f, i| if (c.eq(f.key, key)) {
                        idx = i;
                        break;
                    };
                    if (idx == null) {
                        try self.fields.append(self.a, .{ .key = try self.a.dupe(u8, key) });
                        idx = self.fields.items.len - 1;
                    }
                    const chunks = &self.fields.items[idx.?].chunks;
                    try chunks.add(self.a, val.string);

                    if (c.eq(key, "content") or c.eq(key, "reasoning_content") or c.eq(key, "refusal")) {
                        const reasoning = c.eq(key, "reasoning_content");
                        if (val.string.len > 0) {
                            self.observed = true;
                            // 相邻同类内容合并为一段；类型切换时开新段，以保留 blocks 的顺序。
                            const kind: @FieldType(Segment, "kind") = if (reasoning) .reasoning else .text;
                            if (self.segments.items.len == 0 or self.segments.items[self.segments.items.len - 1].kind != kind) try self.segments.append(self.a, .{ .kind = kind });
                            // The field already owns this chunk; the segment indexes the same bytes.
                            try self.segments.items[self.segments.items.len - 1].chunks.addRef(self.a, chunks.parts.getLast());
                            // 增量立即转发给调用方（用于流式展示）。
                            if (p.stream_probe) |probe| if (!reasoning) probe.mark(.parsed, val.string);
                            try self.sink.emit(if (reasoning) .{ .reasoning_delta = val.string } else .{ .text_delta = val.string });
                        }
                    }
                    // 非字符串字段（如对象值）原样保存到 native，供回放使用。
                } else try c.put(self.a, &self.native, try self.a.dupe(u8, key), try c.clone(self.a, val));
            }

            if (tool_calls) |calls| try self.toolDeltas(calls);

            // length is an explicit cap, but still requires the final [DONE].
            if (j.get(choice, "finish_reason")) |reason| if (reason != .null) {
                const s = j.string(reason) orelse return error.InvalidEvent;
                self.ended = true;
                if (c.eq(s, "stop")) {
                    self.finish_reason = .stop;
                } else if (c.eq(s, "tool_calls")) {
                    self.finish_reason = .tool_calls;
                } else if (c.eq(s, "length")) {
                    self.output_limited = true;
                } else {
                    // 未接受的结束原因本身就是原始失败原因，直接保留。
                    self.error_text = self.error_policy.line(self.a, s);
                    self.failed = true;
                }
            };
        }
    }

    // Bailian sends id:"" and sometimes name:null on argument chunks.
    // Ignore placeholders only after this index has supplied the field.
    // https://help.aliyun.com/zh/model-studio/qwen-function-calling
    fn toolField(self: *const Stream, obj: j.Value, key: []const u8, known: bool) ?j.Value {
        const value = j.get(obj, key) orelse return null;
        if (self.bailian_tools and known and (value == .null or (value == .string and value.string.len == 0))) return null;
        return value;
    }

    /// 合并 tool_calls 增量：按 index 找到或创建调用，id/name/arguments 分块累积。
    fn toolDeltas(self: *Stream, value: j.Value) !void {
        for (try c.list(value)) |delta| {
            const index = j.uint(j.get(delta, "index")) orelse return error.InvalidEvent;

            var idx: ?usize = null;
            for (self.calls.items, 0..) |call, i| if (call.index == index) {
                idx = i;
                break;
            };
            if (idx == null) {
                try self.calls.append(self.a, .{ .index = std.math.cast(usize, index) orelse return error.InvalidEvent, .native = c.object(self.a), .function = c.object(self.a) });
                idx = self.calls.items.len - 1;
                // 工具调用在首次出现时占据一个内容段，保证与文本的相对顺序。
                try self.segments.append(self.a, .{ .kind = .tool, .call = idx.? });
            }
            const call = &self.calls.items[idx.?];

            // 工具增量也算已观察到的输出（即使还没有文本）。
            self.observed = true;

            // id 首次出现时记录；之后必须保持一致。
            const id_field = self.toolField(delta, "id", call.id != null);
            if (id_field) |v| {
                const id = j.string(v) orelse return error.InvalidEvent;
                if (id.len == 0) return error.InvalidToolId;
                if (call.id) |old| {
                    if (!c.eq(old, id)) return error.InconsistentToolId;
                } else call.id = try self.a.dupe(u8, id);
                // 不同调用不能共用同一 id，否则无法将 tool_result 与调用一一对应。
                for (self.calls.items, 0..) |other, i| if (i != idx.? and other.id != null and c.eq(other.id.?, id)) return error.DuplicateToolId;
            }

            // 目前只支持 function 类型的工具。
            if (j.get(delta, "type")) |v| {
                if (!c.eq(j.string(v) orelse return error.InvalidEvent, "function")) return error.InvalidEvent;
            }

            // Metadata-only headers also publish a preview; unrelated JSON does not.
            var emit_preview = id_field != null;
            var arguments: []const u8 = "";
            // 函数名与参数分块累积；参数增量同时实时转发为 tool_delta。
            if (j.get(delta, "function")) |f| {
                if (f != .object) return error.InvalidEvent;
                const name_field = self.toolField(f, "name", call.name.len != 0);
                if (name_field) |v| {
                    const fragment = j.string(v) orelse return error.InvalidEvent;
                    if (fragment.len != 0) try call.name.add(self.a, fragment);
                    call.preview_write = writeName(call.name);
                }
                arguments = if (j.get(f, "arguments")) |v| j.string(v) orelse return error.InvalidEvent else "";
                if (j.get(f, "arguments") != null) try call.args.add(self.a, arguments);
                emit_preview = emit_preview or name_field != null or j.get(f, "arguments") != null;
                // 函数对象中的其他未知字段保存到 call.function，用于原样回放。
                var it = f.object.iterator();
                while (it.next()) |kv| {
                    if (!c.eq(kv.key_ptr.*, "name") and !c.eq(kv.key_ptr.*, "arguments")) try c.put(self.a, &call.function, try self.a.dupe(u8, kv.key_ptr.*), try c.clone(self.a, kv.value_ptr.*));
                }
            }

            if (emit_preview) {
                // Borrow a bounded cumulative snapshot only for this callback. Never
                // join into the response arena on each argument chunk.
                var name_buffer: [1024]u8 = undefined;
                var name: []const u8 = "";
                if (call.name.len <= name_buffer.len) {
                    var offset: usize = 0;
                    for (call.name.parts.items) |part| {
                        @memcpy(name_buffer[offset..][0..part.len], part);
                        offset += part.len;
                    }
                    name = name_buffer[0..offset];
                }
                try self.sink.emit(.{ .tool_delta = .{ .index = @intCast(index), .arguments = arguments, .name = name, .call_id = call.id, .write_file = call.preview_write, .argument_bytes = call.args.len } });
            }

            // 除已知字段外的其他字段保存到 call.native。
            var it = delta.object.iterator();
            while (it.next()) |kv| {
                const k = kv.key_ptr.*;
                if (!c.eq(k, "index") and !c.eq(k, "id") and !c.eq(k, "type") and !c.eq(k, "function")) try c.put(self.a, &call.native, try self.a.dupe(u8, k), try c.clone(self.a, kv.value_ptr.*));
            }
        }
    }
    /// 结束流：校验完整性（[DONE]、finish_reason、工具调用一致性），并生成标准化结果。
    pub fn finish(self: *Stream) !p.Outcome {
        try self.state.finish();

        // 上游已报错：返回失败，但携带已观察到的 usage 与原始错误文本。
        if (self.failed) {
            var out = c.failure(self.observed, self.token_usage, self.raw_usage, self.error_text orelse "error event");
            out.failure.provider_code = self.provider_code;
            return out;
        }

        // 缺少 [DONE] 或 finish_reason 说明流被截断，不能当作完整响应。
        if (!self.done or !self.ended) return error.TruncatedStream;
        // Do not construct a Response/replay or validate partial tool arguments as a success.
        if (self.output_limited) return c.outputLimit(self.observed, self.token_usage, self.raw_usage, "finish_reason: length");
        if (self.finish_reason == null) return error.TruncatedStream;

        // finish_reason 与是否存在工具调用必须一致。
        if ((self.finish_reason.? == .tool_calls) != (self.calls.items.len != 0)) return error.InvalidFinishReason;

        // 重建完整的 assistant 消息 JSON，用于之后的回放。
        try c.put(self.a, &self.native, "role", j.str("assistant"));
        for (self.fields.items) |field| try c.put(self.a, &self.native, field.key, j.str(try field.chunks.join(self.a)));

        // Reject unreplayable output before exposing executable calls, but retain final usage.
        if (self.refused) {
            _ = replayText(j.string(j.get(self.native, "content")) orelse "", j.string(j.get(self.native, "refusal")) orelse "") catch |err|
                return .{ .failure = .{ .kind = .protocol, .message = @errorName(err), .observed_content = self.observed, .usage = self.token_usage, .raw_usage_json = self.raw_usage } };
        }

        // content 缺失时补 null，与 Chat Completions 规范保持一致。
        if (j.get(self.native, "content") == null) try c.put(self.a, &self.native, "content", .null);

        var tools = j.array(self.a);

        // normalized 与 calls 列表同序（seg.call 指向此处），每项为规范化后的 ToolCall。
        const normalized = try self.a.alloc(p.ToolCall, self.calls.items.len);

        // Native array is index ordered; block order records the first observed position.
        for (0..self.calls.items.len) |index| {
            var found: ?usize = null;
            for (self.calls.items, 0..) |call, n| if (call.index == index) {
                found = n;
                break;
            };
            const n = found orelse return error.InvalidToolIndex;
            const call = &self.calls.items[n];

            // 每个工具调用都必须有 id 和名称，参数必须是合法 JSON。
            const id = call.id orelse return error.InvalidToolId;
            const name = try call.name.join(self.a);
            if (name.len == 0) return error.InvalidEvent;
            const args = try call.args.join(self.a);
            c.arguments(args) catch |err| {
                if (err != error.InvalidToolArguments) return err;
                const trimmed = std.mem.trim(u8, args, " \t\r\n");
                const reason = if (trimmed.len == 0)
                    "missing or empty arguments"
                else if (trimmed[0] != '{')
                    "expected a JSON object"
                else
                    "invalid JSON object";
                self.argument_failure = try std.fmt.allocPrint(self.a, "InvalidToolArguments in tool call {d} ({s}). No tools from this reply ran.", .{ index + 1, reason });
                return err;
            };
            try c.put(self.a, &call.function, "name", j.str(name));
            try c.put(self.a, &call.function, "arguments", j.str(args));
            try c.put(self.a, &call.native, "id", j.str(id));
            try c.put(self.a, &call.native, "type", j.str("function"));
            try c.put(self.a, &call.native, "function", call.function);
            try j.append(&tools, call.native);
            normalized[n] = .{ .id = id, .name = name, .arguments = args };
        }

        // 将规范化后的 tool_calls 写回 native，供回放使用。
        if (self.calls.items.len != 0) try c.put(self.a, &self.native, "tool_calls", tools);

        // 按到达顺序构造 blocks：文本、思维或工具调用。
        const blocks = try self.a.alloc(p.Block, self.segments.items.len);
        for (self.segments.items, blocks) |seg, *block| block.* = switch (seg.kind) {
            .text => .{ .text = try seg.chunks.join(self.a) },
            .reasoning => .{ .reasoning = try seg.chunks.join(self.a) },
            .tool => .{ .tool_call = normalized[seg.call] },
        };

        // retain_turn：存在 role/content/tool_calls 之外的字段时，需要保留整轮原始 JSON 以便回放。
        var retain_turn = !c.onlyKeys(self.native, &.{ "role", "content", "tool_calls" });
        for (self.calls.items) |call| {
            retain_turn = retain_turn or !c.onlyKeys(call.native, &.{ "id", "type", "function" }) or
                !c.onlyKeys(call.function, &.{ "name", "arguments" });
        }

        // 成功结果：携带 usage、结束原因与可回放的 native JSON。
        return .{ .success = .{ .message = .{ .role = .assistant, .blocks = blocks, .replay = .{ .scope = try c.scopeCopy(self.a, self.scope), .json = try j.encode(self.a, self.native), .retain_turn = retain_turn } }, .finish = self.finish_reason.?, .refused = self.refused, .unsupported_output = self.unsupported_output, .usage = self.token_usage, .raw_usage_json = self.raw_usage } };
    }
};
