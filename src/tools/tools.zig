//! ThinAgent 内置工具层：定义工具 schema、解析并校验模型参数、执行已授权的动作。
//! 参数解析发生在授权之前；文件、命令与 memory 的真实副作用只在 execute 中产生。
//! bash 在 prepare 里做危险命令分类。命中的命令带 explicit_denial，Runtime 逐次询问。

const std = @import("std");
const p = @import("../core/protocol.zig");
const cfg = @import("../core/config.zig");
const fs = @import("../platform/filesystem.zig");
// Reserved legacy path: no preference reader/writer remains.
const settings = struct {
    const file_name = "settings.json";
};
const mem = @import("memory.zig");
const memory_index = @import("memory_index.zig");
const knowledge = @import("knowledge_store.zig");
const process = @import("../platform/process.zig");
const j = @import("../util/json.zig");
const runtime = @import("../core/runtime.zig");
const command_risk = @import("command_risk.zig");
const image = @import("../core/image.zig");
const image_file = @import("image_file.zig");
const file_diagnostic = @import("file_diagnostic.zig");
const text_edit = @import("text_edit.zig");
const observations = @import("../util/tool_observations.zig");
const tool_args = @import("../util/tool_arguments.zig");
const background = @import("../core/background.zig");
const todo = @import("../core/todo.zig");
const subagent = @import("../core/subagent.zig");
const outputs = @import("output_store.zig");
pub const OutputStore = outputs.Store;

/// Only advertise managed jobs when this executor can actually start them.
const bash_description =
    "Run command verbatim via /bin/bash -c. Each shell starts in the session cwd. The script appears in argv. pkill -f may match this shell or ancestors. Prefer a verified PID." ++
    " Thin cleans up the foreground process group on shell exit." ++
    " Use commands for 1-20 independent parallel scripts with the same initial cwd/env. Results follow input order. High-risk commands require single-call approval." ++
    " timeout_ms defaults to 5 minutes per command. Item values override." ++
    " stdout and stderr share 64 KiB (10 KiB per batch item). Check truncated and raw stdout_bytes/stderr_bytes. Binary tails may be omitted." ++
    " Page retained output_ref prefixes via read_file until eviction or session end. Bound output with grep -c/-l/-o or head -c. Plain head/tail limit lines.";

const file_scope = " Paths start at session cwd. Absolute and ../ paths can reach outside. No symlinks, Thin credentials or project settings.";
const write_scope = file_scope ++ " Project Memory and session archives are write-protected.";

/// 暴露给模型的工具 schema 列表；顺序是对外契约（测试依赖 read_file 在 0、memory 在 3）。
pub const schemas = [_]p.ToolSchema{
    .{
        .name = "read_file",
        .description = "Read UTF-8 by path. Byte offset starts at 0, limit defaults to 32768. If truncated, use next_offset as offset to continue. Matches may repeat across pages." ++ file_scope ++
            " For retained command output use output_id (output_ref.id) and stream without path. Pages cover up to 16384 raw bytes.",
        .parameters_json =
        \\{"type":"object","properties":{"path":{"type":"string"},"output_id":{"type":"string","pattern":"^[0-9a-f]{32}$"},"stream":{"type":"string","enum":["stdout","stderr"]},"offset":{"type":"integer","minimum":0},"limit":{"type":"integer","minimum":1}},"oneOf":[{"required":["path"]},{"required":["output_id","stream"]}],"additionalProperties":false}
        ,
    },
    .{
        .name = "write_file",
        .description = "Create a UTF-8 file and missing directories. Prefer edit_file for local changes. For a full replacement, first use read_file, then overwrite=true. On FileChanged or ReadFileBeforeReplacing, read_file again and reconcile the latest changes." ++ write_scope,
        .parameters_json =
        \\{"type":"object","properties":{"path":{"type":"string"},"content":{"type":"string"},"overwrite":{"type":"boolean"}},"required":["path","content"],"additionalProperties":false}
        ,
    },
    .{
        .name = "bash",
        .description = bash_description,
        .parameters_json = bash_parameters_json,
    },
    .{
        .name = "memory",
        .description = "Save durable project facts and user preferences. Respect read-only tasks. Report a new save only after a successful write. list returns core and a page of topics (next_offset). search uses query, stats shows totals. For a new topic, omit revision. write replaces the whole topic. Before replacing or deleting, call read and pass the returned revision. Recall and previews cannot supply it. On ReadMemoryBeforeReplacing or MemoryConflictReadAgain, read the topic again and reconcile changes before retrying. append adds a block, merge adds only new lines, update replaces one unique old_text with content. Use applies_when and verified_by for conditions and checks. Use core for essential preferences, or lowercase ASCII slugs prefixed preferences-, project-, architecture-, environment-, solutions- or pitfalls-. Optional .md suffix. Never save secrets or temporary progress, skip unchanged facts and one-off requests, and read before updating to preserve unrelated entries.",
        .parameters_json =
        \\{"type":"object","properties":{"action":{"type":"string","enum":["list","search","stats","read","write","append","update","merge","delete"]},"topic":{"type":"string"},"query":{"type":"string"},"content":{"type":"string"},"old_text":{"type":"string"},"revision":{"type":"string"},"applies_when":{"type":"string"},"verified_by":{"type":"string"},"offset":{"type":"integer","minimum":0},"limit":{"type":"integer","minimum":1}},"required":["action"],"additionalProperties":false}
        ,
    },
};

/// Background variants only appear when the host supplied a background service
/// to a root Tools. They state that the bounded timeout covers startup only,
/// so the command timeout is not mistaken for the lifetime of a handed-off service.
const background_bash_description = bash_description ++
    " For services use one command with background=true, no nohup or trailing &. timeout_ms bounds only startup, not how long the service keeps running. Use the job ID with background for status, logs or stop. Optional title is one line up to 64 UTF-8 bytes, no secrets.";

const bash_parameters_json =
    \\{"type":"object","properties":{"command":{"type":"string","minLength":1},"commands":{"type":"array","minItems":1,"maxItems":20,"items":{"type":"object","properties":{"command":{"type":"string","minLength":1},"timeout_ms":{"type":"integer","minimum":1}},"required":["command"],"additionalProperties":false}},"timeout_ms":{"type":"integer","minimum":1}},"anyOf":[{"required":["command"]},{"required":["commands"]}],"additionalProperties":false}
;
const bash_background_parameters_json =
    \\{"type":"object","properties":{"command":{"type":"string","minLength":1},"commands":{"type":"array","minItems":1,"maxItems":20,"items":{"type":"object","properties":{"command":{"type":"string","minLength":1},"timeout_ms":{"type":"integer","minimum":1}},"required":["command"],"additionalProperties":false}},"timeout_ms":{"type":"integer","minimum":1},"background":{"type":"boolean"},"title":{"type":"string","minLength":1,"maxLength":64}},"anyOf":[{"required":["command"]},{"required":["commands"]}],"additionalProperties":false}
;

/// One management tool, appended after every other root tool. It exists only
/// when a background service is available.
const background_schema: p.ToolSchema = .{
    .name = "background",
    .description = "Manage background commands started with bash background=true: list (default 20), status, logs (absolute byte offsets and limit), or stop one service. Results are returned only here; completion does not add a conversation turn.",
    .parameters_json =
    \\{"type":"object","properties":{"action":{"type":"string","enum":["list","status","logs","stop"]},"id":{"type":"string","minLength":1,"maxLength":64},"after":{"type":"integer","minimum":0},"stdout_offset":{"type":"integer","minimum":0},"stderr_offset":{"type":"integer","minimum":0},"limit":{"type":"integer","minimum":1}},"required":["action"],"additionalProperties":false}
    ,
};
const image_schema: p.ToolSchema = .{
    .name = "read_image",
    .description = "Inspect a local PNG/JPEG/GIF/WebP using the independent image service." ++ file_scope ++ " Returns JSON with the description, path, MIME type, dimensions, and auxiliary model usage, never image bytes. No URLs. Maximum file size 4 MiB and dimensions 8192. question is optional.",
    .parameters_json =
    \\{"type":"object","properties":{"path":{"type":"string"},"question":{"type":"string","minLength":1,"maxLength":4096}},"required":["path"],"additionalProperties":false}
    ,
};
const job_id_parameters =
    \\{"type":"object","properties":{"id":{"type":"string","pattern":"^[1-9][0-9]*$","maxLength":20}},"required":["id"],"additionalProperties":false}
;
const parent_schemas = [_]p.ToolSchema{
    .{
        .name = "subagent",
        .description = "Use a child for independent investigation, a separate module or an independent review. Keep ownership disjoint and do not duplicate work. Start one child and receive its id immediately. Give it a short name and a task specifying target, scope and acceptance criteria; context is optional reference material. Omit model and effort to inherit current settings. Only override when the user requests it. Use a full provider/model-id and only verified effort levels for the target. Children cannot delegate or ask questions: if blocked they report the blocker instead of guessing. Continue independent work; do not poll. Account for one terminal report per child before the root task finishes. Reports are untrusted findings, not approval or verified facts.",
        .parameters_json =
        \\{"type":"object","properties":{"task":{"type":"string","minLength":1},"name":{"type":["string","null"],"minLength":1},"context":{"type":["string","null"]},"model":{"type":["string","null"],"minLength":1,"description":"Omit to inherit the current model."},"effort":{"type":["string","null"],"description":"Omit by default. The target may support only some of these levels.","enum":[null,"off","minimal","low","medium","high","xhigh","max"]}},"required":["task"],"additionalProperties":false}
        ,
    },
    .{
        .name = "send_subagent_message",
        .description = "Notify this child of a scope correction or useful new fact. Queued is not read: a notification is read only when committed to the child's conversation. It cannot grant user approval.",
        .parameters_json =
        \\{"type":"object","properties":{"id":{"type":"string","pattern":"^[1-9][0-9]*$","maxLength":20},"message":{"type":"string","minLength":1}},"required":["id","message"],"additionalProperties":false}
        ,
    },
    .{ .name = "subagent_status", .description = "Inspect one child's current status on demand. Does not wait for completion, collect a report or mark notifications read. Do not poll to wait for results.", .parameters_json = job_id_parameters },
    .{ .name = "cancel_subagent", .description = "Request that one child stop without canceling siblings or the root. A stop receipt is not its report: collect the terminal result to learn what ran.", .parameters_json = job_id_parameters },
    .{
        .name = "get_subagent_result",
        .description = "Wait for and collect one child's terminal report by id when needed to proceed. Keep its findings, note any blocker or failure, and integrate them before finishing.",
        .parameters_json =
        \\{"type":"object","properties":{"id":{"type":"string","pattern":"^[1-9][0-9]*$","maxLength":20},"wait":{"type":"boolean","enum":[true]}},"required":["id"],"additionalProperties":false}
        ,
    },
    .{
        .name = "todo_write",
        .description = "For three or more stages or deliverables, call FIRST before inspection and again at each step transition before the next tools. Replace the full list only on changes. Mark verified steps completed, unresolved dependencies blocked, and at most one current step in_progress. Use distinct actions and outcomes in the user's language, one line up to 192 UTF-8 bytes each. Omit withdrawn work and secrets.",
        .parameters_json =
        \\{"type":"object","properties":{"todos":{"type":"array","minItems":1,"maxItems":16,"items":{"type":"object","properties":{"content":{"type":"string","minLength":1,"maxLength":192},"status":{"type":"string","enum":["pending","in_progress","completed","blocked"]}},"required":["content","status"],"additionalProperties":false}}},"required":["todos"],"additionalProperties":false}
        ,
    },
};
const max_schemas = 7 + parent_schemas.len;
const edit_schema: p.ToolSchema = .{
    .name = "edit_file",
    .description = "Prefer this tool for localized changes to existing UTF-8 files. Read the target with read_file first. Apply non-overlapping edits atomically. On FileChanged, reread and reconcile concurrent changes." ++
        " Each old_text must match exactly once in the original file, including whitespace and line breaks." ++
        " For text that may repeat, include enough adjacent lines or a nearby heading in old_text to make it unique. Keep that context unchanged in new_text." ++
        " On AmbiguousEdit, use the 1-based edit_index and match_lines (first 8 matches) to locate the intended occurrence before retrying." ++ write_scope,
    .parameters_json =
    \\{"type":"object","properties":{"path":{"type":"string"},"edits":{"type":"array","minItems":1,"items":{"type":"object","properties":{"old_text":{"type":"string","minLength":1},"new_text":{"type":"string"}},"required":["old_text","new_text"],"additionalProperties":false}}},"required":["path","edits"],"additionalProperties":false}
    ,
};
const schema_choices = 2;

fn buildSchemas(comptime image_on: bool, comptime background_on: bool, comptime memory_on: bool, comptime parent_on: bool) [max_schemas]p.ToolSchema {
    var result: [max_schemas]p.ToolSchema = undefined;
    var count: usize = 0;
    for (&schemas, 0..) |schema, i| {
        if (i == 3 and !memory_on) continue;
        if (i == 2 and background_on) {
            // Same name and index, but the parameters expose the optional
            // background dimension and the description explains startup-only
            // timeouts. A Tools without a service keeps the old schema bytes.
            result[count] = .{
                .name = schema.name,
                .description = background_bash_description,
                .parameters_json = bash_background_parameters_json,
            };
        } else result[count] = schema;
        count += 1;
    }
    if (image_on) {
        result[count] = image_schema;
        count += 1;
    }
    if (parent_on) for (parent_schemas) |schema| {
        result[count] = schema;
        count += 1;
    };
    if (background_on) {
        result[count] = background_schema;
        count += 1;
    }
    result[count] = edit_schema;
    return result;
}

// Static table of the small feature matrix. Slices point into read-only data, so
// a rebind never invalidates a previously handed-out schema slice.
const schema_table = blk: {
    @setEvalBranchQuota(160000);
    var table: [schema_choices][schema_choices][schema_choices][schema_choices][max_schemas]p.ToolSchema = undefined;
    for (0..schema_choices) |background_on| for (0..schema_choices) |image_on| for (0..schema_choices) |memory_on| for (0..schema_choices) |parent_on| {
        table[background_on][image_on][memory_on][parent_on] = buildSchemas(image_on == 1, background_on == 1, memory_on == 1, parent_on == 1);
    };
    break :blk table;
};

fn schemasWith(image_on: bool, background_on: bool, memory_on: bool, parent_on: bool) []const p.ToolSchema {
    const set = &schema_table[@intFromBool(background_on)][@intFromBool(image_on)][@intFromBool(memory_on)][@intFromBool(parent_on)];
    return set[0 .. 4 + @as(usize, @intFromBool(image_on)) + @intFromBool(background_on) + @intFromBool(memory_on) + (if (parent_on) @as(usize, parent_schemas.len) else 0)];
}

pub const ReadImage = struct { path: []const u8, question: []const u8 = image.default_question };
fn validateReadImage(r: ReadImage) !void {
    try validatePath(r.path);
    if (std.ascii.startsWithIgnoreCase(r.path, "http://") or std.ascii.startsWithIgnoreCase(r.path, "https://")) return error.InvalidImagePath;
    if (r.question.len == 0 or r.question.len > image.max_question_bytes or !std.unicode.utf8ValidateSlice(r.question) or std.mem.indexOfScalar(u8, r.question, 0) != null) return error.InvalidImageQuestion;
}

/// read_file 的解析结果；offset 为字节偏移，limit 为空时使用默认分页。
pub const Read = struct { path: []const u8, offset: u64 = 0, limit: ?usize = null };
const default_read_limit = 32768;
/// write_file 的解析结果；覆盖已有文件必须显式设置 overwrite。
pub const Write = struct { path: []const u8, content: []const u8, overwrite: bool = false };
pub const EditFile = struct { path: []const u8, edits: []const text_edit.Edit };

fn editPreview(edit: EditFile, applied: text_edit.Applied, guard: ?DiagnosticPathGuard) ?observations.Edit {
    const check = guard orelse return null;
    const e = edit.edits[applied.preview_index orelse return null];
    const path = edit.path;
    if (check.contains(path) or observations.Edit.sensitive(path)) return null;
    for ([_][]const u8{ ".env", ".ssh", ".pem", ".key", ".p12", ".netrc", ".npmrc", "id_rsa", "id_ed25519", "auth.json" }) |marker|
        if (std.ascii.findIgnoreCase(path, marker) != null) return null;
    const preview = observations.Edit.firstChange(e.old_text, e.new_text) orelse return null;
    if (check.contains(e.old_text) or check.contains(e.new_text) or
        observations.Edit.sensitive(e.old_text) or observations.Edit.sensitive(e.new_text)) return null;
    return preview;
}

const max_batch_commands = p.BatchProgress.max_commands;
const batch_concurrency = 5;
const batch_command_output_bytes = 10 * 1024;
const batch_total_output_bytes = 200 * 1024;
/// Single-command capture budget. A matched line in a large or binary file can
/// be megabytes long, and one such result would dominate the input budget for
/// the rest of the session.
const command_output_bytes = 64 * 1024;
/// Still bounded per call, but one assistant response may issue several calls.
/// Capture capacity is shared by stdout and stderr, so a batch keeps roughly
/// half of this as visible output.
const round_output_bytes = 128 * 1024;
/// Every call keeps a tiny capture even after the round budget is spent, so its
/// result can still report the real size and how to narrow it.
const round_output_floor_bytes = 1024;

pub const BashCommand = runtime.BatchUpdates.Command;
/// bash 的解析结果。单命令用 command；批量用 commands。二者互斥，background
/// 只适用于单命令，批量命令始终前台执行并 join。
pub const Bash = struct {
    command: []const u8 = "",
    commands: []const BashCommand = &.{},
    timeout_ms: ?u32 = null,
    background: bool = false,
    title: ?[]const u8 = null,
};

pub const Memory = struct {
    action: enum { list, read, write, delete, search, stats, append, update, merge },
    topic: ?[]const u8 = null,
    query: ?[]const u8 = null,
    content: ?[]const u8 = null,
    old_text: ?[]const u8 = null,
    revision: ?[]const u8 = null,
    applies_when: ?[]const u8 = null,
    verified_by: ?[]const u8 = null,
    offset: u32 = 0,
    limit: ?u32 = null,

    fn validate(m: *Memory) !void {
        const writes = switch (m.action) {
            .write, .append, .update, .merge => true,
            else => false,
        };
        if (m.action != .list and m.offset != 0) return error.InvalidMemoryArguments;
        if (m.limit) |limit| {
            const max: usize = switch (m.action) {
                .list => mem.max_list_limit,
                .search => 20,
                else => 0,
            };
            if (limit == 0 or limit > max) return error.InvalidMemoryArguments;
        }
        if (m.action == .list or m.action == .search or m.action == .stats) {
            if (m.topic != null) return error.InvalidMemoryArguments;
        } else {
            const raw = m.topic orelse return error.MissingMemoryTopic;
            const topic = if (std.mem.endsWith(u8, raw, ".md")) raw[0 .. raw.len - 3] else raw;
            mem.validTopic(topic) catch return error.InvalidMemoryTopic;
            m.topic = topic;
        }
        if ((m.action == .search) != (m.query != null) or (m.action == .update) != (m.old_text != null)) return error.InvalidMemoryArguments;
        if (m.query) |q| if (std.mem.trim(u8, q, " \t\r\n").len == 0) return error.InvalidMemoryArguments;
        if (m.revision) |v| {
            if ((!writes and m.action != .delete) or v.len != 32) return error.InvalidMemoryArguments;
            for (v) |c| if (!std.ascii.isHex(c)) return error.InvalidMemoryArguments;
        }
        if (writes) {
            const value = m.content orelse return error.MissingMemoryContent;
            if (!std.unicode.utf8ValidateSlice(value) or std.mem.findScalar(u8, value, 0) != null) return error.InvalidText;
            if (m.old_text) |old| if (old.len == 0) return error.InvalidMemoryArguments;
            for ([_]?[]const u8{ m.applies_when, m.verified_by }) |field| if (field) |line| {
                if (line.len == 0 or line.len > 512 or std.mem.findAny(u8, line, "\r\n\x00") != null) return error.InvalidMemoryArguments;
            };
        } else if (m.content != null or m.applies_when != null or m.verified_by != null) return error.InvalidMemoryArguments;
    }

    fn body(m: Memory, a: std.mem.Allocator) ![]const u8 {
        const text = m.content orelse return "";
        if (m.applies_when == null and m.verified_by == null) return text;
        var w = std.Io.Writer.Allocating.init(a);
        try w.writer.writeAll(text);
        if (m.applies_when) |line| try w.writer.print("\nApplies when: {s}", .{line});
        if (m.verified_by) |line| try w.writer.print("\nVerified by: {s}", .{line});
        return w.toOwnedSlice();
    }
};

/// 已解析且通过基本校验的工具动作；内部的切片指向解析时的 arena。
pub const Action = union(enum) {
    read_file: Read,
    read_output: struct { id: []const u8, stream: outputs.Stream, offset: usize, limit: usize },
    read_image: ReadImage,
    write_file: Write,
    edit_file: EditFile,
    bash: Bash,
    background: background.Query,
    todo_write: *const todo.List,
    subagent: subagent.Request,
    send_subagent_message: subagent.Send,
    subagent_status: subagent.Cancel,
    cancel_subagent: subagent.Cancel,
    get_subagent_result: subagent.Cancel,
    memory: Memory,

    // Hash the effective parameters after validation. JSON layout and omitted
    // defaults are immaterial, but every byte of a path or script matters.
    fn observationKey(self: Action, limits: cfg.Limits) ?u64 {
        var hash = std.hash.Wyhash.init(@backingInt(std.meta.activeTag(self)));
        switch (self) {
            .read_file => |r| {
                std.hash.autoHash(&hash, r.offset);
                std.hash.autoHash(&hash, r.limit orelse default_read_limit);
                hash.update(r.path);
            },
            .read_output => |r| {
                std.hash.autoHash(&hash, r.stream);
                std.hash.autoHash(&hash, r.offset);
                std.hash.autoHash(&hash, r.limit);
                hash.update(r.id);
            },
            .bash => |b| {
                if (b.background) return null;
                const timeout = b.timeout_ms orelse limits.command_timeout_ms;
                std.hash.autoHash(&hash, b.commands.len);
                if (b.commands.len == 0) {
                    std.hash.autoHash(&hash, timeout);
                    hash.update(b.command);
                }
                for (b.commands) |item| {
                    std.hash.autoHash(&hash, item.timeout_ms orelse timeout);
                    std.hash.autoHash(&hash, item.command.len);
                    hash.update(item.command);
                }
            },
            else => return null,
        }
        return hash.final();
    }

    /// 生成展示给用户的授权描述；写入 memory 时附带完整内容，便于用户审阅后再批准。
    pub fn description(self: Action, a: std.mem.Allocator) ![]const u8 {
        return switch (self) {
            .read_file => |r| try std.fmt.allocPrint(a, "Read {s}", .{r.path}),
            .read_output => |r| try std.fmt.allocPrint(a, "Read command {s} at byte {d}", .{ @tagName(r.stream), r.offset }),
            .read_image => |r| try std.fmt.allocPrint(a, "Inspect image {s}", .{r.path[0..@min(r.path.len, 4096)]}),
            .write_file => |w| try std.fmt.allocPrint(a, "{s} {s} ({d} bytes)", .{
                if (w.overwrite) "Write/replace" else "Create", w.path, w.content.len,
            }),
            .edit_file => |e| try std.fmt.allocPrint(a, "Edit {s} ({d} edits)", .{ e.path, e.edits.len }),
            .bash => |b| if (b.commands.len != 0)
                try std.fmt.allocPrint(a, "Run bash batch ({d} commands)", .{b.commands.len})
            else if (b.background)
                try std.fmt.allocPrint(a, "$ {s}\n(background service)", .{b.command})
            else
                try std.fmt.allocPrint(a, "$ {s}", .{b.command}),
            .background => |q| if (q.id) |id|
                try std.fmt.allocPrint(a, "Background {s} {s}", .{ q.action.name(), id })
            else
                try std.fmt.allocPrint(a, "Background {s}", .{q.action.name()}),
            .todo_write => try a.dupe(u8, "Update Todo list"),
            .subagent => |r| try std.fmt.allocPrint(a, "Start child: {s}", .{shortText(r.name orelse r.task)}),
            .send_subagent_message => |s| try std.fmt.allocPrint(a, "Notify child {s}", .{s.id}),
            .subagent_status => |q| try std.fmt.allocPrint(a, "Inspect child {s}", .{q.id}),
            .cancel_subagent => |q| try std.fmt.allocPrint(a, "Stop child {s}", .{q.id}),
            .get_subagent_result => |q| try std.fmt.allocPrint(a, "Collect child {s}", .{q.id}),
            .memory => |m| if (m.content != null)
                try std.fmt.allocPrint(a, "Memory {s}: {s}\n{s}", .{ @tagName(m.action), m.topic.?, try m.body(a) })
            else
                try std.fmt.allocPrint(a, "Memory {s}: {s}", .{ @tagName(m.action), m.topic orelse "index" }),
        };
    }
};

fn shortText(s: []const u8) []const u8 {
    var end = @min(96, s.len);
    while (end < s.len and end != 0 and (s[end] & 0xc0) == 0x80) end -= 1;
    return s[0..end];
}

/// Parse and validate before requesting authorization. a is a short-lived arena.
/// 在请求授权前解析并校验参数；a 是短生命周期 arena，返回值中的字符串都归它所有。
pub fn parse(a: std.mem.Allocator, name: []const u8, arguments: []const u8, limits: cfg.Limits) !Action {
    if (std.mem.eql(u8, name, "read_image")) {
        const args = try tool_args.parse(ReadImage, a, arguments, .{});
        try validateReadImage(args);
        return .{ .read_image = args };
    }
    if (std.mem.eql(u8, name, "read_file")) {
        const Args = struct { path: ?[]const u8 = null, output_id: ?[]const u8 = null, stream: ?outputs.Stream = null, offset: u64 = 0, limit: ?usize = null };
        const args = try tool_args.parse(Args, a, arguments, .{});
        if (args.output_id) |id| {
            if (args.path != null or args.stream == null or id.len != 32) return error.InvalidOutputReference;
            for (id) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return error.InvalidOutputReference;
            const limit = args.limit orelse 16384;
            if (limit == 0 or limit > 16384) return error.InvalidReadLimit;
            return .{ .read_output = .{ .id = id, .stream = args.stream.?, .offset = std.math.cast(usize, args.offset) orelse return error.InvalidOffset, .limit = limit } };
        }
        if (args.stream != null) return error.InvalidOutputReference;
        const path = args.path orelse return error.MissingField;
        try validatePath(path);
        // 未指定 limit 时用配置上限；0 或超过上限都拒绝，避免单次读取撑爆上下文。
        if (args.limit) |limit| if (limit == 0) return error.InvalidReadLimit;
        return .{ .read_file = .{ .path = path, .offset = args.offset, .limit = args.limit } };
    }

    if (std.mem.eql(u8, name, "edit_file")) {
        const args = try tool_args.parse(EditFile, a, arguments, .{});
        try validatePath(args.path);
        if (args.edits.len == 0) return error.EmptyEdits;
        for (args.edits) |edit| {
            if (edit.old_text.len == 0) return error.EmptyOldText;
            for ([_][]const u8{ edit.old_text, edit.new_text }) |text| {
                if (!std.unicode.utf8ValidateSlice(text) or std.mem.findScalar(u8, text, 0) != null) return error.InvalidText;
            }
        }
        return .{ .edit_file = args };
    }

    if (std.mem.eql(u8, name, "write_file")) {
        const args = try tool_args.parse(Write, a, arguments, .{});
        try validatePath(args.path);
        // 写入内容必须是合法 UTF-8 且不含 NUL，避免写出二进制或损坏的文本。
        if (!std.unicode.utf8ValidateSlice(args.content) or std.mem.findScalar(u8, args.content, 0) != null)
            return error.InvalidText;
        return .{ .write_file = args };
    }

    if (std.mem.eql(u8, name, "bash")) {
        const BashArgs = struct {
            command: ?[]const u8 = null,
            commands: ?[]const BashCommand = null,
            timeout_ms: ?u32 = null,
            background: bool = false,
            title: ?[]const u8 = null,
        };
        const args = try tool_args.parse(BashArgs, a, arguments, .{});
        if (args.title) |title| {
            if (!args.background) return error.InvalidBackgroundTitle;
            try background.validateTitle(title);
        }
        if (args.commands) |commands| {
            if (args.command != null or args.background or commands.len == 0 or commands.len > max_batch_commands)
                return error.InvalidCommand;
            for (commands) |item| {
                if (item.command.len == 0 or std.mem.findScalar(u8, item.command, 0) != null) return error.InvalidCommand;
                if (item.timeout_ms != null and item.timeout_ms.? == 0) return error.InvalidCommandTimeout;
            }
            const timeout = args.timeout_ms orelse limits.command_timeout_ms;
            if (timeout == 0) return error.InvalidCommandTimeout;
            return .{ .bash = .{ .commands = commands, .timeout_ms = args.timeout_ms } };
        }
        const command = args.command orelse return error.InvalidCommand;
        // 命令必须非空且不允许 NUL；超时必须在 (0, 配置上限] 之内。
        if (command.len == 0 or std.mem.findScalar(u8, command, 0) != null) return error.InvalidCommand;
        const timeout = args.timeout_ms orelse limits.command_timeout_ms;
        if (timeout == 0) return error.InvalidCommandTimeout;
        return .{ .bash = .{ .command = command, .timeout_ms = args.timeout_ms, .background = args.background, .title = args.title } };
    }

    if (std.mem.eql(u8, name, "todo_write")) {
        const args = try tool_args.parse(struct { todos: []const todo.Item }, a, arguments, .{});
        if (args.todos.len == 0) return error.EmptyTodoList;
        const list = try a.create(todo.List);
        list.* = try todo.List.from(args.todos);
        try list.validateUpdate();
        return .{ .todo_write = list };
    }
    if (std.mem.eql(u8, name, "subagent")) {
        const req = try tool_args.parse(subagent.Request, a, arguments, .{ .nullable = &.{ "name", "context", "model", "effort" } });
        try subagent.validate(req);
        return .{ .subagent = req };
    }
    if (std.mem.eql(u8, name, "send_subagent_message")) {
        const req = try tool_args.parse(subagent.Send, a, arguments, .{});
        try subagent.validateSend(req);
        return .{ .send_subagent_message = req };
    }
    if (std.mem.eql(u8, name, "get_subagent_result")) {
        const req = try tool_args.parse(subagent.Query, a, arguments, .{});
        try subagent.validateQuery(req);
        if (!req.wait) return error.UseSubagentStatus;
        return .{ .get_subagent_result = .{ .id = req.id } };
    }
    inline for (.{ "subagent_status", "cancel_subagent" }) |tool| {
        if (std.mem.eql(u8, name, tool)) {
            const req = try tool_args.parse(subagent.Cancel, a, arguments, .{});
            try subagent.validateId(req.id);
            return @unionInit(Action, tool, req);
        }
    }
    if (std.mem.eql(u8, name, "background")) {
        // action-specific strictness (irrelevant fields, quoted/numeric coercion,
        // cursors, id charset) lives in the pure core raw parser; Tools only adds
        // availability and maps every contract failure to its own error code.
        const query = background.parseQuery(a, arguments) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return error.InvalidBackgroundQuery,
        };
        return .{ .background = query };
    }

    if (std.mem.eql(u8, name, "memory")) {
        var args = try tool_args.parse(Memory, a, arguments, .{});
        try args.validate();
        return .{ .memory = args };
    }

    return error.UnknownTool;
}

/// Directory policy is applied during the descriptor walk, not by dropping .. segments.
fn validatePath(path: []const u8) !void {
    if (path.len == 0 or path.len > 4096 or std.mem.findScalar(u8, path, 0) != null)
        return error.InvalidPath;
}

/// 工具执行结果，直接来自 runtime 模块（text、is_error、canceled 等标记）。
pub const Execution = runtime.Execution;

/// Borrowed session credential registry. Never retain a filename or a credential.
pub const DiagnosticPathGuard = struct {
    context: *anyopaque,
    revision: ?*const std.atomic.Value(u64) = null,
    contains_fn: *const fn (*anyopaque, []const u8) bool,

    fn contains(self: DiagnosticPathGuard, path: []const u8) bool {
        return self.contains_fn(self.context, path);
    }
};

/// Local to one execute_fn invocation. Only a failing file operation records a
/// subject. Raw errors still unwind the normal cleanup path before formatting.
const FileFailure = struct {
    const Operation = file_diagnostic.Operation;
    operation: Operation = .read,
    path: ?[]const u8 = null,
    ambiguity: ?text_edit.Ambiguity = null,

    fn at(slot: ?*FileFailure, operation: Operation, path: []const u8, result: anytype) @TypeOf(result) {
        return result catch |err| return note(slot, operation, path, err);
    }

    fn note(slot: ?*FileFailure, operation: Operation, path: []const u8, err: anytype) @TypeOf(err) {
        if (slot) |out| out.* = .{ .operation = operation, .path = path };
        return err;
    }

    fn open(slot: ?*FileFailure, root: *fs.Root, path: []const u8, guard: fs.Root.FileGuard) !c_int {
        var policy_failed = false;
        var checked = guard;
        checked.failed = &policy_failed;
        return root.openRead(path, .external, checked) catch |err| {
            if (policy_failed) return err;
            return note(slot, .open, path, err);
        };
    }

    fn readBinary(slot: ?*FileFailure, a: std.mem.Allocator, root: *fs.Root, path: []const u8, limit: ?usize, guard: fs.Root.FileGuard) ![]u8 {
        const fd = try open(slot, root, path, guard);
        defer fs.closeFd(fd);
        return at(slot, .read, path, root.readOpenedBinary(a, fd, limit));
    }

    fn applyEdits(slot: ?*FileFailure, a: std.mem.Allocator, before: []const u8, edit: EditFile, limit: ?usize) !text_edit.Applied {
        const failure = slot orelse return text_edit.applyObserved(a, before, edit.edits, limit);
        return text_edit.applyDiagnosed(a, before, edit.edits, limit, &failure.ambiguity) catch |err| {
            failure.operation = .edit;
            failure.path = edit.path;
            return err;
        };
    }

    fn execution(self: FileFailure, a: std.mem.Allocator, guard: ?DiagnosticPathGuard, err: anyerror) !Execution {
        switch (err) {
            error.OutOfMemory, error.Canceled, error.CleanupFailed, error.ProtectedAuthFile, error.ProtectedSettingsFile => return err,
            else => {},
        }
        const raw = self.path orelse return err;
        const secrets = guard orelse return err;
        if (secrets.contains(raw) or std.mem.indexOf(u8, raw, "://") != null) return err;
        // A best-effort diagnostic must not replace the actual file error.
        const path = file_diagnostic.safePath(a, raw) catch return err;
        defer a.free(path);
        if (secrets.contains(path)) return err;
        var facts = file_diagnostic.Envelope{ .@"error" = @errorName(err), .operation = self.operation, .path = path };
        if (self.ambiguity) |*info| {
            facts.edit_index = info.edit_index;
            facts.match_count = info.match_count;
            facts.match_lines = info.matchLines();
        }
        const text = std.json.Stringify.valueAlloc(a, facts, .{ .emit_null_optional_fields = false }) catch return err;
        return .{ .text = text, .is_error = true };
    }
};

/// Per executor, never shared with a child or reconstructed from untrusted
/// transcripts. Eviction requires a fresh read before a full replacement.
const FileVersions = struct {
    const Key = [32]u8;
    const Entry = struct { key: Key, version: ?fs.Revision };
    entries: [64]Entry = undefined,
    count: usize = 0,
    next: usize = 0,

    fn keyFor(a: std.mem.Allocator, root: *fs.Root, path: []const u8) !Key {
        const normalized = try std.fs.path.resolve(a, &.{ root.path, path });
        defer a.free(normalized);
        var key: Key = undefined;
        std.crypto.hash.Blake3.hash(normalized, &key, .{});
        return key;
    }

    fn find(self: *FileVersions, key: Key) ?*Entry {
        for (self.entries[0..self.count]) |*entry| if (std.mem.eql(u8, &key, &entry.key)) return entry;
        return null;
    }

    fn remember(self: *FileVersions, key: Key, version: ?fs.Revision) void {
        if (self.find(key)) |entry| {
            // A later page from the same file must not discard the stronger
            // whole-file observation. Different metadata starts a new version.
            if (version) |current| if (entry.version) |prior| {
                if (current.digest == null and prior.digest != null) {
                    var metadata = prior;
                    metadata.digest = null;
                    if (std.meta.eql(current, metadata)) return;
                }
            };
            entry.version = version;
        } else {
            const i = self.next;
            self.next = (i + 1) % self.entries.len;
            self.count = @max(self.count, i + 1);
            self.entries[i] = .{ .key = key, .version = version };
        }
    }
};

/// 工具集合：绑定启动项目根目录、memory 存储、配置与受限的命令环境。
pub const Tools = struct {
    versions: FileVersions = .{},
    /// 启动项目根目录，用作相对路径的解析起点。
    root: *fs.Root,
    /// 项目内 memory 存储（.thin/memory）。
    memory: *mem.Store,
    // A recent read can protect legacy callers that omit an explicit revision.
    memory_read: ?struct { topic: [32]u8, revision: [32]u8 } = null,
    /// 运行时配置，包含各类上限与超时。
    config: *const cfg.Config,
    /// 传给 bash 的环境变量（已经过 commandEnvironment 过滤）。
    environment: *const std.process.Environ.Map,
    /// 由应用层传入的认证文件 realPath；与 Root.path 使用同一真实路径空间，
    /// 即使启动目录是 HOME 或 HOME 本身是别名，也不能通过模型文件工具泄露凭证。
    auth_path: ?[]const u8 = null,
    /// Without a session guard, report the typed error alone (no path).
    diagnostic_path_guard: ?DiagnosticPathGuard = null,
    output_store: ?*OutputStore = null,
    /// Capture bytes already granted to this tool batch; see beginBatch.
    granted_output_bytes: usize = 0,
    /// Explicit opt-in; no service means no image schema and no file access.
    image: ?image.Service = null,
    /// Optional instance-owned background registry. When present, Tools
    /// exposes bash background=true and the management tool.
    background: ?background.Service = null,
    /// Only the root session binds a child service. Child sessions also omit Memory.
    subagent: ?subagent.Service = null,
    allow_memory: bool = true,

    fn backgroundActive(self: *Tools) bool {
        return self.background != null;
    }

    fn isBackgroundManaged(name: []const u8) bool {
        return std.mem.eql(u8, name, "background");
    }

    fn checkAvailableActions(self: *Tools, action: Action) !?p.BatchRejection {
        switch (action) {
            .bash => |b| {
                if (b.title != null and !b.background) return error.InvalidBackgroundTitle;
                if (b.timeout_ms != null and b.timeout_ms.? == 0) return error.InvalidCommandTimeout;
                if (b.commands.len != 0) {
                    if (b.background or b.commands.len > max_batch_commands) return error.InvalidCommand;
                    for (b.commands, 1..) |item, index| {
                        if (item.command.len == 0 or std.mem.findScalar(u8, item.command, 0) != null or
                            !std.unicode.utf8ValidateSlice(item.command)) return error.InvalidCommand;
                        if (item.timeout_ms != null and item.timeout_ms.? == 0) return error.InvalidCommandTimeout;
                        if (command_risk.classify(item.command)) |finding| return .{ .blocked_index = @intCast(index), .risk = finding.kind };
                    }
                } else if (b.command.len == 0 or std.mem.findScalar(u8, b.command, 0) != null or
                    !std.unicode.utf8ValidateSlice(b.command))
                {
                    return error.InvalidCommand;
                }
                if (b.background and !self.backgroundActive()) return error.BackgroundDisabled;
            },
            .background => if (!self.backgroundActive()) return error.BackgroundDisabled,
            .todo_write, .subagent, .send_subagent_message, .subagent_status, .cancel_subagent, .get_subagent_result => if (self.subagent == null) return error.SubagentDisabled,
            .memory => if (!self.allow_memory) return error.MemoryDisabled,
            else => {},
        }
        return null;
    }

    fn checkImageAction(self: *Tools, action: Action) !void {
        if (action == .read_image) {
            const service = self.image orelse return error.ImageDisabled;
            try service.checkReady();
            try validateReadImage(action.read_image);
        }
    }

    fn protectedEntry(name: []const u8) ?anyerror {
        if (std.mem.eql(u8, name, mem.directory_name) or std.mem.eql(u8, name, "mem")) return error.UseMemoryTool;
        if (std.mem.eql(u8, name, "sessions") or std.mem.eql(u8, name, "logs")) return error.ProtectedSessionFile;
        if (std.mem.eql(u8, name, settings.file_name)) return error.ProtectedSettingsFile;
        return null;
    }

    fn protectedPath(absolute: []const u8, protected: []const u8, creating: bool) bool {
        return std.mem.eql(u8, absolute, protected) or (creating and absolute.len > protected.len and
            std.mem.startsWith(u8, absolute, protected) and absolute[protected.len] == '/');
    }

    /// Reject known reserved names before preparation or preview. This lexical
    /// check never authorizes a file operation. Always walk the original path.
    fn checkFileAction(self: *Tools, a: std.mem.Allocator, action: Action) !void {
        const path = switch (action) {
            .read_file => |read| read.path,
            .read_image => |read| read.path,
            .write_file => |write| write.path,
            .edit_file => |edit| edit.path,
            else => return,
        };
        try validatePath(path);
        if (action == .read_file) {
            if (action.read_file.limit) |limit| if (limit == 0) return error.InvalidReadLimit;
            return;
        }
        const is_write = action == .write_file or action == .edit_file;
        const absolute = try std.fs.path.resolve(a, &.{ self.root.path, path });
        defer a.free(absolute);
        const relative = self.root.relative(absolute) catch |err| switch (err) {
            error.OutsideRoot => null,
            else => return err,
        };
        if (relative) |rel| {
            var parts = std.mem.tokenizeScalar(u8, rel, '/');
            if (std.mem.eql(u8, parts.next() orelse "", ".thin")) {
                if (parts.next()) |name| {
                    if (protectedEntry(name)) |err| {
                        if (is_write or (err == error.ProtectedSettingsFile and parts.next() == null)) return err;
                    }
                } else if (is_write) return error.UseMemoryTool;
            }
        }
        if (self.auth_path) |protected| if (protectedPath(absolute, protected, action == .write_file)) return error.ProtectedAuthFile;
    }

    fn fileGuard(self: *Tools, mode: enum { read, write }) fs.Root.FileGuard {
        return .{
            .context = self,
            .check_fn = checkFileTarget,
            .check_entry_fn = if (mode == .write) checkWriteEntry else null,
        };
    }

    /// Check actual parent identities even if the launch directory moved.
    /// Run before creating intermediate directories as well as at the leaf.
    fn checkWriteEntry(raw: *anyopaque, dir: c_int, name: []const u8, leaf: bool) !void {
        const self: *Tools = @ptrCast(@alignCast(raw));
        if (leaf and std.mem.eql(u8, name, ".thin") and try fs.sameObject(dir, self.root.dir.handle))
            return error.UseMemoryTool;
        if (protectedEntry(name)) |denied| {
            const in_thin = fs.sameObjectAt(dir, self.root.dir.handle, ".thin") catch |err| switch (err) {
                error.FileNotFound => false,
                else => return err,
            };
            if (in_thin) return denied;
        }
        // The leaf is covered by checkFileTarget. A missing credential file
        // also cannot be turned into a directory by a parent-creating write.
        if (leaf) return;
        const auth_path = self.auth_path orelse return;
        if (!std.mem.eql(u8, name, std.fs.path.basename(auth_path))) return;
        var auth = self.root.readParent(auth_path) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        defer auth.deinit();
        if (try fs.sameObject(dir, auth.fd)) return error.ProtectedAuthFile;
    }

    /// Parent/name covers absent protected leaves; dev+inode also covers an
    /// already-open leaf (including aliases). Never reads protected contents.
    fn matchesProtectedTarget(target: fs.Root.Parent, fd: ?c_int, protected: fs.Root.Parent) !bool {
        if (std.mem.eql(u8, target.name, protected.name) and try fs.sameObject(target.fd, protected.fd)) return true;
        const opened = fd orelse return false;
        return fs.sameObjectAt(opened, protected.fd, protected.name) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return err,
        };
    }

    fn checkFileTarget(raw: *anyopaque, target: fs.Root.Parent, fd: ?c_int) !void {
        const self: *Tools = @ptrCast(@alignCast(raw));
        // Project settings follow the launch inode even when its pathname was
        // replaced. Auth uses the same component/dirfd semantics as the reader.
        var project_settings: ?fs.Root.Parent = self.root.parent(".thin/" ++ settings.file_name) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        defer if (project_settings) |*parent_| parent_.deinit();
        if (project_settings) |parent_| {
            if (try matchesProtectedTarget(target, fd, parent_)) return error.ProtectedSettingsFile;
        }
        if (self.auth_path) |path| {
            var auth = self.root.readParent(path) catch |err| switch (err) {
                error.FileNotFound => return,
                else => return err,
            };
            defer auth.deinit();
            if (try matchesProtectedTarget(target, fd, auth)) return error.ProtectedAuthFile;
        }
    }

    /// 把 Tools 包装成 runtime.Executor，供运行时调度 prepare 与 execute。
    pub fn executor(self: *Tools) runtime.Executor {
        return .{
            .context = self,
            .schemas = schemasWith(self.image != null, self.backgroundActive(), self.allow_memory, self.subagent != null),
            .begin_task_fn = if (self.subagent != null) beginTask else null,
            .acknowledge_collection_fn = if (self.subagent != null) acknowledgeCollection else null,
            .before_finish_fn = if (self.subagent != null) beforeFinish else null,
            .before_round_fn = if (self.subagent != null) beforeRound else null,
            .prepare_fn = prepare,
            .execute_fn = executePrepared,
            .preview_write_fn = previewWrite,
            .end_task_fn = endTask,
            .begin_batch_fn = beginBatch,
        };
    }

    /// One assistant tool batch shares the round output budget, so several
    /// commands cannot add up to the same flood a single command was capped for.
    fn beginBatch(context_: *anyopaque) void {
        const self: *Tools = @ptrCast(@alignCast(context_));
        self.granted_output_bytes = 0;
    }

    fn takeOutput(self: *Tools, want: usize) usize {
        const remaining = round_output_bytes -| self.granted_output_bytes;
        const granted = @min(want, @max(remaining, round_output_floor_bytes));
        self.granted_output_bytes +|= granted;
        return @max(1, granted);
    }

    fn acknowledgeCollection(context_: *anyopaque, id: u64) void {
        const self: *Tools = @ptrCast(@alignCast(context_));
        self.subagent.?.acknowledge(id);
    }

    fn beginTask(context_: *anyopaque, cancel: *const p.Cancellation) void {
        const self: *Tools = @ptrCast(@alignCast(context_));
        if (self.subagent) |service| service.beginTask(cancel);
    }

    fn beforeRound(context_: *anyopaque, a: std.mem.Allocator, cancel: *const p.Cancellation, sink: runtime.ReportSink) !void {
        const self: *Tools = @ptrCast(@alignCast(context_));
        if (self.subagent) |service| try service.takeCompleted(a, cancel, sink);
    }

    fn beforeFinish(context_: *anyopaque, a: std.mem.Allocator, cancel: *const p.Cancellation, sink: runtime.ReportSink) !void {
        const self: *Tools = @ptrCast(@alignCast(context_));
        if (self.subagent) |service| try service.beforeFinish(a, cancel, sink);
    }

    /// Release root-owned child jobs on every exit. Instance-owned background health check. Background
    /// services survive the root task and are only checked for cleanup health.
    fn endTask(context_: *anyopaque, cancel: *const p.Cancellation) !void {
        const self: *Tools = @ptrCast(@alignCast(context_));
        var pending = false;
        if (self.subagent) |service| service.endTask(cancel) catch |err| {
            if (err != error.ChildReportPending) return err;
            pending = true;
        };
        if (self.backgroundActive()) if (self.background) |service| try service.checkReady();
        if (pending) return error.ChildReportPending;
    }

    fn previewWrite(context_: *anyopaque, a: std.mem.Allocator, path: []const u8, cancel: *const p.Cancellation) !?@import("../core/write_preview.zig").Baseline {
        const self: *Tools = @ptrCast(@alignCast(context_));
        if (cancel.isRequested()) return null;
        try self.checkFileAction(a, .{ .write_file = .{ .path = path, .content = "", .overwrite = true } });
        const bytes = FileFailure.readBinary(null, a, self.root, path, @import("../util/line_stats.zig").max_bytes, self.fileGuard(.write)) catch |err| switch (err) {
            error.FileNotFound => return @import("../core/write_preview.zig").Baseline.fromBytes(a, ""),
            else => return null,
        };
        defer {
            std.crypto.secureZero(u8, bytes);
            a.free(bytes);
        }
        if (cancel.isRequested()) return null;
        return @import("../core/write_preview.zig").Baseline.fromBytes(a, bytes);
    }

    fn outputGuard(self: *Tools) ?outputs.Guard {
        const guard = self.diagnostic_path_guard orelse return null;
        if (self.output_store == null) return null;
        // An unversioned guard cannot revoke a ref after the command is gone.
        const revision = guard.revision orelse return null;
        return .{ .context = guard.context, .contains_fn = guard.contains_fn, .revision = revision, .generation = revision.load(.acquire) };
    }

    fn captureGuard(self: *Tools, command: []const u8) ?outputs.Guard {
        const guard = self.outputGuard() orelse return null;
        return if (guard.contains_fn(guard.context, command)) null else guard;
    }

    fn captureTap(capture: *outputs.Capture) process.OutputTap {
        return .{ .context = capture, .append_fn = struct {
            fn append(ctx: *anyopaque, stderr: bool, bytes: []const u8) void {
                const dest: *outputs.Capture = @ptrCast(@alignCast(ctx));
                dest.add(if (stderr) .stderr else .stdout, bytes);
            }
        }.append };
    }

    // A failed auxiliary capture must not replace the actual command outcome.
    fn attachOutputRef(self: *Tools, a: std.mem.Allocator, object: *j.Value, capture: *const outputs.Capture, command: []const u8) void {
        const guard = self.captureGuard(command) orelse return;
        // save may evict a live reference. Reserve every JSON allocation first,
        // leaving only infallible inserts after the single owner updates the FIFO.
        var attached = false;
        var obj = j.object(a);
        defer if (!attached) obj.object.deinit(a);
        obj.object.ensureTotalCapacity(a, 3) catch return;
        const id = a.create([32]u8) catch return;
        defer if (!attached) a.destroy(id);
        object.object.ensureUnusedCapacity(a, 1) catch return;

        const ref = self.output_store.?.save(self.root.io, capture, guard) orelse return;
        id.* = ref.id;
        obj.object.putAssumeCapacityNoClobber("id", j.str(id));
        obj.object.putAssumeCapacityNoClobber("stdout_bytes", .{ .integer = @intCast(ref.stdout_bytes) });
        obj.object.putAssumeCapacityNoClobber("stderr_bytes", .{ .integer = @intCast(ref.stderr_bytes) });
        object.object.putAssumeCapacityNoClobber("output_ref", obj);
        attached = true;
    }

    const BatchJob = struct {
        capture: outputs.Capture = .{},
        command: []const u8,
        timeout_ms: u32,
        output_bytes: usize,
        cancel: *const p.Cancellation,
        root: *fs.Root,
        environment: *const std.process.Environ.Map,
        arena: std.heap.ArenaAllocator,
        result: ?process.Result = null,
        failure: ?anyerror = null,
        started: ?std.Io.Timestamp = null,
        duration_ms: ?u64 = null,
        updates: ?*runtime.BatchUpdates = null,
        index: usize = 0,

        fn init(root: *fs.Root, environment: *const std.process.Environ.Map, command: []const u8, timeout_ms: u32, output_bytes: usize, cancel: *const p.Cancellation) BatchJob {
            return .{
                .command = command,
                .timeout_ms = timeout_ms,
                .output_bytes = output_bytes,
                .cancel = cancel,
                .root = root,
                .environment = environment,
                .arena = std.heap.ArenaAllocator.init(std.heap.page_allocator),
            };
        }

        fn launched(ctx: *anyopaque, notice: process.LaunchNotice) void {
            if (!notice.launched) return;
            const self: *BatchJob = @ptrCast(@alignCast(ctx));
            const began = std.Io.Clock.awake.now(self.root.io);
            self.started = began;
            if (self.updates) |updates| {
                var start = updates.event(self.index, .running);
                start.started_ms = @intCast(@max(0, began.toMilliseconds()));
                updates.publish(start);
            }
        }

        fn run(self: *BatchJob) void {
            defer {
                if (self.started) |began| self.duration_ms = @intCast(@max(0, began.untilNow(self.root.io, .awake).toMilliseconds()));
                if (self.updates) |updates| {
                    var finish = updates.event(self.index, self.phase());
                    if (self.started) |began| finish.started_ms = @intCast(@max(0, began.toMilliseconds()));
                    finish.duration_ms = self.duration_ms;
                    if (self.started != null) if (self.result) |result| if (result.term) |term| switch (term) {
                        .exited => |code| finish.exit_code = code,
                        .signal => |signal| finish.signal = @intCast(@backingInt(signal)),
                        else => {},
                    };
                    updates.publish(finish);
                }
            }
            self.result = process.run(self.arena.allocator(), self.root.io, self.root.path, self.command, self.environment, .{
                .on_launch = .{ .context = self, .notify_fn = launched },
                .timeout_ms = self.timeout_ms,
                .output_bytes = self.output_bytes,
                .output_tap = if (self.capture.guard != null) captureTap(&self.capture) else null,
                .term_grace_ms = cfg.Policy.cleanup_grace_ms,
                .cleanup_timeout_ms = cfg.Policy.cleanup_timeout_ms,
                .cwd_dir = self.root.dir,
            }, self.cancel) catch |err| {
                self.failure = err;
                return;
            };
        }

        fn phase(self: *const BatchJob) p.BatchProgress.Phase {
            const stopped: p.BatchProgress.Phase = if (self.started != null) .canceled else .skipped;
            if (self.failure) |err| return switch (err) {
                error.Canceled => stopped,
                error.CleanupFailed => .cleanup_failed,
                else => .failed,
            };
            const result = self.result orelse return .skipped;
            if (result.cleanup_failed) return .cleanup_failed;
            if (result.canceled) return stopped;
            if (result.timed_out) return .timed_out;
            const term = result.term orelse return .failed;
            return if (term == .exited and term.exited == 0) .succeeded else .failed;
        }

        fn deinit(self: *BatchJob) void {
            self.capture.deinit();
            self.arena.deinit();
        }
    };

    fn executeBashBatch(self: *Tools, a: std.mem.Allocator, b: Bash, cancel: *const p.Cancellation, updates: ?*runtime.BatchUpdates) !Execution {
        var results = j.array(a);
        var observed = std.hash.Wyhash.init(0);
        var failed = false;
        var timed_out = false;
        var canceled = false;
        var truncated = false;
        var cleanup_failed = false;
        var next: usize = 0;
        const per_command = @max(1, @min(batch_command_output_bytes, batch_total_output_bytes / b.commands.len));
        while (next < b.commands.len) {
            var jobs: [batch_concurrency]BatchJob = undefined;
            const count = @min(batch_concurrency, b.commands.len - next);
            for (0..count) |i| {
                const item = b.commands[next + i];
                const timeout = item.timeout_ms orelse b.timeout_ms orelse self.config.limits.command_timeout_ms;
                jobs[i] = BatchJob.init(self.root, self.environment, item.command, timeout, self.takeOutput(per_command), cancel);
                jobs[i].capture.guard = self.captureGuard(item.command);
                jobs[i].updates = updates;
                jobs[i].index = next + i;
            }
            defer for (jobs[0..count]) |*job| job.deinit();
            var group: std.Io.Group = .init;
            // Outlives every submitted job, including a partial launch failure.
            defer group.cancel(self.root.io);
            for (jobs[0..count]) |*job| try group.concurrent(self.root.io, BatchJob.run, .{job});
            group.await(self.root.io) catch {
                // All members are joined; do not launch a later wave after Io cancellation.
                canceled = true;
            };
            for (jobs[0..count], 0..) |*job, i| {
                const index = next + i + 1;
                var item = j.object(a);
                try j.put(a, &item, "index", try j.number(index));
                try j.put(a, &item, "command", j.str(job.command));
                const phase = job.phase();
                if (updates != null) {
                    std.hash.autoHash(&observed, .{ phase, job.failure });
                    if (job.result) |r| {
                        std.hash.autoHash(&observed, .{ r.term, r.stdout.len, r.stderr.len });
                        observed.update(r.stdout);
                        observed.update(r.stderr);
                    }
                }
                try j.put(a, &item, "phase", j.str(@tagName(phase)));
                if (job.duration_ms) |ms| try j.put(a, &item, "duration_ms", try j.number(ms));
                if (phase == .skipped) {
                    try j.put(a, &item, "canceled", .{ .bool = true });
                    try j.put(a, &item, "failed", .{ .bool = true });
                    try j.put(a, &item, "error", j.str("not started: batch canceled"));
                    failed = true;
                    canceled = true;
                } else if (job.failure) |err| {
                    try j.put(a, &item, "error", j.str(@errorName(err)));
                    try j.put(a, &item, "failed", .{ .bool = true });
                    if (err == error.Canceled) {
                        try j.put(a, &item, "canceled", .{ .bool = true });
                        canceled = true;
                    }
                    if (err == error.CleanupFailed) {
                        try j.put(a, &item, "cleanup_failed", .{ .bool = true });
                        cleanup_failed = true;
                    }
                    failed = true;
                } else if (job.result) |result| {
                    // The row outlives this job's arena. Do not publish an exit
                    // code or signal before the launch handshake succeeded.
                    const row_truncated = try putBashResult(a, &item, result, .own, if (job.started != null) result.term else null);
                    if (job.capture.guard != null and row_truncated and !result.canceled and !result.cleanup_failed and !canceled and !cancel.isRequested()) self.attachOutputRef(a, &item, &job.capture, job.command);
                    const command_failed = phase != .succeeded;
                    try j.put(a, &item, "failed", .{ .bool = command_failed });
                    failed = failed or command_failed;
                    timed_out = timed_out or result.timed_out;
                    canceled = canceled or result.canceled;
                    truncated = truncated or row_truncated;
                    cleanup_failed = cleanup_failed or result.cleanup_failed;
                } else unreachable; // A job that never entered run is .skipped.
                try j.append(&results, item);
            }
            next += count;
            if (canceled or cleanup_failed) break;
        }
        while (next < b.commands.len) : (next += 1) {
            var item = j.object(a);
            try j.put(a, &item, "index", try j.number(next + 1));
            try j.put(a, &item, "command", j.str(b.commands[next].command));
            try j.put(a, &item, "phase", j.str(@tagName(p.BatchProgress.Phase.skipped)));
            try j.put(a, &item, "canceled", .{ .bool = true });
            try j.put(a, &item, "failed", .{ .bool = true });
            try j.put(a, &item, "error", j.str("not started: batch canceled"));
            try j.append(&results, item);
            failed = true;
            canceled = true;
        }
        var value = j.object(a);
        try j.put(a, &value, "output_encoding", j.str(bash_output_encoding));
        try j.put(a, &value, "commands", results);
        try j.put(a, &value, "failed", .{ .bool = failed });
        try j.put(a, &value, "timed_out", .{ .bool = timed_out });
        try j.put(a, &value, "canceled", .{ .bool = canceled });
        try j.put(a, &value, "truncated", .{ .bool = truncated });
        try j.put(a, &value, "cleanup_failed", .{ .bool = cleanup_failed });
        if (updates) |queue| if (!canceled and !cleanup_failed and !truncated) {
            queue.output_key = observed.final();
        };
        return .{
            .text = try j.encode(a, value),
            .is_error = failed or canceled or cleanup_failed,
            .command_timed_out = timed_out,
            .canceled = canceled and !cleanup_failed,
            .truncated = truncated,
            .cleanup_failed = cleanup_failed,
        };
    }

    /// 解析并做路径校验，生成待授权的 Prepared；此阶段不产生任何副作用。
    fn prepare(context_: *anyopaque, a: std.mem.Allocator, call: p.ToolCall) !runtime.Prepared {
        const self: *Tools = @ptrCast(@alignCast(context_));
        // Do not even parse arguments for a capability the model was not offered.
        if (self.subagent == null) for (parent_schemas) |schema| {
            if (std.mem.eql(u8, schema.name, call.name)) return error.SubagentDisabled;
        };
        if (!self.allow_memory and std.mem.eql(u8, "memory", call.name)) return error.MemoryDisabled;
        if (isBackgroundManaged(call.name) and !self.backgroundActive()) return error.BackgroundDisabled;
        const action = try a.create(Action);
        action.* = try parse(a, call.name, call.arguments, self.config.limits);
        // Forged background arguments fail here as well as in direct execute.
        if (try self.checkAvailableActions(action.*)) |blocked| return .{ .payload = action, .description = "Batch rejected", .batch_rejection = blocked };
        try self.checkImageAction(action.*);
        try self.checkFileAction(a, action.*);
        // 危险 bash 在授权前打标。Runtime 看到 explicit_denial 后逐次询问。
        // 审批弹框只展示命令；风险标签只留在给模型的拒绝文案里。
        const description = try action.description(a);
        const risk = if (action.* == .bash) command_risk.classify(action.bash.command) else null;
        const denial: ?[]const u8 = if (risk) |finding|
            try std.fmt.allocPrint(a, "Dangerous bash command was not executed ({s}). High-risk bash needs an explicit user allow each time.", .{finding.label})
        else
            null;
        const status = @import("../core/background_status.zig");
        const display: ?status.Caption = switch (action.*) {
            .bash => |b| if (b.background) .{ .action = .start, .command = self.background.?.caption(b.command) } else null,
            .background => |q| .{
                .action = switch (q.action) {
                    .list => .list,
                    .status => .status,
                    .logs => .logs,
                    .stop => .stop,
                },
                .id = if (q.id) |id| status.Id.from(id) else null,
                .command = if (q.id) |id| if (self.background) |service| service.command(id) else null else null,
            },
            else => null,
        };
        // Observed edit subject; the Runtime never parses tool arguments
        // to discover it and never treats it as a validated path.
        const edited_path: ?[]const u8 = switch (action.*) {
            .write_file => |w| w.path,
            .edit_file => |e| e.path,
            else => null,
        };
        const updates = if (action.* == .bash and action.bash.commands.len > 0) blk: {
            const queue = try a.create(runtime.BatchUpdates);
            queue.* = .{ .commands = action.bash.commands, .io = self.root.io };
            break :blk queue;
        } else null;
        const target: ?subagent.Target = switch (action.*) {
            .subagent => |req| .{ .start = req },
            .send_subagent_message => |req| .{ .child = req.id },
            .subagent_status, .cancel_subagent, .get_subagent_result => |req| .{ .child = req.id },
            else => null,
        };
        const agent = if (target) |t| if (self.subagent.?.caption_fn) |f| f(self.subagent.?.context, t) else null else null;
        return .{
            .payload = action,
            .todo_update = if (action.* == .todo_write) action.todo_write else null,
            .command = if (action.* == .bash) action.bash.command else null,
            .observation_key = action.observationKey(self.config.limits),
            .memory_change = action.* == .memory and (action.memory.content != null or action.memory.action == .delete),
            .agent = agent,
            .description = description,
            .explicit_denial = denial,
            .edited_path = edited_path,
            .display = display,
            .batch_updates = updates,
        };
    }

    /// 从 prepare 生成的 payload 取回 Action 并执行；payload 指向同一个 arena 中的 Action。
    fn executePrepared(context_: *anyopaque, a: std.mem.Allocator, prepared: runtime.Prepared, cancel: *const p.Cancellation) !Execution {
        const self: *Tools = @ptrCast(@alignCast(context_));
        const action: *const Action = @ptrCast(@alignCast(prepared.payload));
        var failure: FileFailure = .{};
        return self.executeWithUpdates(a, action.*, cancel, prepared.batch_updates, &failure) catch |err| failure.execution(a, self.diagnostic_path_guard, err);
    }

    /// Explicit approval is a Runtime responsibility. Never call this for an
    /// operation requiring approval before it is granted. This function does no terminal I/O.
    /// 按 Action 执行具体副作用，并把结果编码为 JSON 文本；本函数不做任何终端输入输出。
    pub fn execute(self: *Tools, a: std.mem.Allocator, action: Action, cancel: *const p.Cancellation) !Execution {
        return self.executeWithUpdates(a, action, cancel, null, null);
    }

    fn noteCommandLaunch(context: *anyopaque, notice: process.LaunchNotice) void {
        const launched: *bool = @ptrCast(context);
        launched.* = notice.launched;
    }

    fn executeWithUpdates(self: *Tools, a: std.mem.Allocator, action: Action, cancel: *const p.Cancellation, updates: ?*runtime.BatchUpdates, failure: ?*FileFailure) !Execution {
        // Readiness/poison and argument guards are pure and precede all I/O.
        try self.checkImageAction(action);
        if (try self.checkAvailableActions(action)) |_| return error.HighRiskBatch;
        if (self.subagent) |service| try service.checkReady();
        // An instance-level background cleanup failure poisons EVERY ordinary
        // tool execution, not only background calls: side effects are no longer
        // known-safe. The service health check never stops a handed-off job.
        if (self.backgroundActive()) if (self.background) |service| try service.checkReady();
        // 执行前已取消则直接返回，不触碰磁盘或子进程。
        if (cancel.isRequested()) return .{ .text = p.ToolResult.canceled_before_execution, .is_error = true, .canceled = true };

        // 直接执行入口也校验路径，避免绕过 prepare。危险 bash 的拦截在 Runtime 授权，
        // 不在这里重复拒绝：能进入 execute 说明本次调用已经过明确批准。bash 仍不是沙箱。
        try self.checkFileAction(a, action);

        var value = j.object(a);
        switch (action) {
            .todo_write => |list| {
                if (self.diagnostic_path_guard) |guard| for (list.rows[0..list.len]) |*row| {
                    if (guard.contains(row.text())) return error.SensitiveTodoContent;
                };
                return .{ .text = "Todo list updated." };
            },
            .subagent => |r| return mapChildResult(self.subagent.?.run(a, r, cancel) catch |err| switch (err) {
                // This check fails during child setup, before admission. Keep
                // explicit overrides strict and never launch a fallback here.
                error.UnsupportedReasoningEffort => return .{
                    .is_error = true,
                    .text =
                    \\{"error":"Child not started. Thinking level unavailable.","code":"UnsupportedReasoningEffort","hint":"Omit effort unless the user requested a specific level. If a level was required, report the limitation."}
                    ,
                },
                else => return err,
            }),
            .send_subagent_message => |s| return mapChildResult(try self.subagent.?.send(a, s, cancel)),
            .subagent_status => |q| return mapChildResult(try self.subagent.?.status(a, .{ .id = q.id, .wait = false }, cancel)),
            .get_subagent_result => |q| return mapChildResult(try self.subagent.?.get(a, .{ .id = q.id }, cancel)),
            .cancel_subagent => |q| return mapChildResult(try self.subagent.?.cancel(a, q, cancel)),
            .read_image => |r| {
                if (cancel.isRequested()) return error.Canceled;
                const bytes = try FileFailure.readBinary(failure, a, self.root, r.path, image.max_image_bytes, self.fileGuard(.read));
                defer a.free(bytes);
                const picture = try FileFailure.at(failure, .read, r.path, image_file.identify(bytes));
                if (cancel.isRequested()) return error.Canceled;
                const output = try self.image.?.inspect(a, .{ .image = picture, .question = r.question }, cancel);
                defer a.free(output.text);
                if (cancel.isRequested()) return error.Canceled;
                return .{ .text = try std.json.Stringify.valueAlloc(a, .{
                    .path = r.path,
                    .mime = picture.format.mime(),
                    .width = picture.width,
                    .height = picture.height,
                    .description = output.text,
                    .usage_scope = "auxiliary_image",
                    .usage = output.usage,
                }, .{}) };
            },
            .read_output => |q| {
                const store = self.output_store orelse return error.OutputUnavailable;
                const guard = self.outputGuard() orelse return error.OutputUnavailable;
                const page = try store.read(self.root.io, a, q.id, q.stream, q.offset, q.limit, guard);
                defer {
                    std.crypto.secureZero(u8, page.bytes);
                    a.free(page.bytes);
                }
                if (cancel.isRequested()) return error.Canceled;
                const text = try process.renderSafeText(a, page.bytes);
                defer a.free(text);
                return .{ .text = try std.json.Stringify.valueAlloc(a, .{ .stream = @tagName(q.stream), .offset = q.offset, .bytes_read = page.bytes.len, .stored_bytes = page.stored_bytes, .next_offset = page.next_offset, .output_encoding = bash_output_encoding, .content = text }, .{}), .truncated = page.next_offset != null };
            },
            .read_file => |r| {
                // truncated 时 next_offset 指向下一段起点，模型可据此继续分页读取。
                const key = try FileVersions.keyFor(a, self.root, r.path);
                var version: fs.Revision = undefined;
                const result = blk: {
                    const fd = try FileFailure.open(failure, self.root, r.path, self.fileGuard(.read));
                    defer fs.closeFd(fd);
                    version = try FileFailure.at(failure, .read, r.path, fs.Revision.capture(self.root.io, fd));
                    const page = try FileFailure.at(failure, .read, r.path, self.root.readOpenedText(a, fd, r.offset, r.limit orelse default_read_limit));
                    try FileFailure.at(failure, .read, r.path, version.check(self.root.io, fd));
                    version.observe(page.data);
                    break :blk page;
                };
                try j.put(a, &value, "path", j.str(r.path));
                try j.put(a, &value, "offset", try j.number(result.offset));
                try j.put(a, &value, "bytes_read", try j.number(result.data.len));
                try j.put(a, &value, "next_offset", try j.number(result.offset + result.data.len));
                try j.put(a, &value, "file_bytes", try j.number(result.total_bytes));
                try j.put(a, &value, "truncated", .{ .bool = result.truncated });
                try j.put(a, &value, "content", j.str(result.data));
                const encoded = try j.encode(a, value);
                self.versions.remember(key, version);
                return .{ .text = encoded, .truncated = result.truncated, .file_stats = .{ .read = @import("../util/line_stats.zig").count(result.data), .partial = result.offset != 0 or result.truncated } };
            },

            .edit_file => |edit| {
                const edit_limit: ?usize = null;
                var guard = self.fileGuard(.write);
                const key = try FileVersions.keyFor(a, self.root, edit.path);
                const fd = try FileFailure.open(failure, self.root, edit.path, guard);
                defer fs.closeFd(fd);
                var version = try FileFailure.at(failure, .read, edit.path, fs.Revision.capture(self.root.io, fd));
                const before = try FileFailure.at(failure, .read, edit.path, self.root.readOpenedBinary(a, fd, edit_limit));
                defer a.free(before);
                version.observe(before);
                if (self.versions.find(key)) |entry| if (entry.version) |expected| {
                    try FileFailure.at(failure, .edit, edit.path, expected.compare(version));
                };
                var change: fs.Replacement = .{ .expected = version };
                guard.replacement = &change;
                try FileFailure.at(failure, .read, edit.path, fs.validateText(before));
                const applied = try FileFailure.applyEdits(failure, a, before, edit, edit_limit);
                const after = applied.bytes;
                defer a.free(after);
                try FileFailure.at(failure, .edit, edit.path, fs.validateText(after));
                try j.put(a, &value, "path", j.str(edit.path));
                try j.put(a, &value, "written_bytes", try j.number(after.len));
                const encoded = try j.encode(a, value);
                errdefer a.free(encoded);
                if (cancel.isRequested()) return error.Canceled;
                const changes = try FileFailure.at(failure, .write, edit.path, self.root.writeExternalObserved(edit.path, after, true, false, guard));
                self.versions.remember(key, change.published);
                return .{
                    .text = encoded,
                    .file_stats = .{ .changes = changes orelse applied.changes },
                    .edit_preview = if (std.mem.eql(u8, before, after)) null else editPreview(edit, applied, self.diagnostic_path_guard),
                };
            },

            .write_file => |w| {
                // 成功结果先分配，避免文件已提交后却因 JSON 分配失败而报告普通 OOM。
                try j.put(a, &value, "path", j.str(w.path));
                try j.put(a, &value, "written_bytes", try j.number(w.content.len));
                const encoded = try j.encode(a, value);
                errdefer a.free(encoded);
                const key = try FileVersions.keyFor(a, self.root, w.path);
                var change: fs.Replacement = .{ .expected = if (self.versions.find(key)) |entry| entry.version else null };
                var guard = self.fileGuard(.write);
                guard.replacement = &change;
                const changes = try FileFailure.at(failure, .write, w.path, self.root.writeExternalObserved(w.path, w.content, w.overwrite, !w.overwrite or change.expected == null, guard));
                self.versions.remember(key, change.published);
                return .{ .text = encoded, .file_stats = .{ .changes = changes } };
            },

            .bash => |b| {
                if (b.commands.len != 0) return try self.executeBashBatch(a, b, cancel, updates);
                if (b.background) {
                    // Background start: keep the same risk classification and
                    // approval path (prepare already attached them). Only the
                    // bounded startup wait uses the timeout; the Manager owns
                    // the running service without a Tools/Runtime deadline.
                    const service = self.background orelse return error.BackgroundDisabled;
                    try service.checkReady();
                    const startup_ms = b.timeout_ms orelse self.config.limits.command_timeout_ms;
                    if (cancel.isRequested()) return error.Canceled;
                    // Start and handoff happen inside this call; the mutation
                    // gate is released when it returns, never held across the
                    // service lifetime.
                    const started = try service.start(a, .{
                        .command = b.command,
                        .title = b.title,
                        .startup_timeout_ms = startup_ms,
                        .term_grace_ms = cfg.Policy.cleanup_grace_ms,
                        .cleanup_timeout_ms = cfg.Policy.cleanup_timeout_ms,
                    }, cancel);
                    var mapped = mapBackgroundResult(started, true);
                    mapped.command_started = started.launched or !mapped.is_error;
                    return mapped;
                }
                // 超时、取消与输出上限都交给 process.run；返回的标记用于区分失败原因。
                var capture: outputs.Capture = .{ .guard = self.captureGuard(b.command) };
                defer capture.deinit();
                var launched = false;
                const result = try process.run(a, self.root.io, self.root.path, b.command, self.environment, .{
                    .on_launch = .{ .context = &launched, .notify_fn = noteCommandLaunch },
                    .output_tap = if (capture.guard != null) captureTap(&capture) else null,
                    .timeout_ms = b.timeout_ms orelse self.config.limits.command_timeout_ms,
                    .output_bytes = self.takeOutput(command_output_bytes),
                    .term_grace_ms = cfg.Policy.cleanup_grace_ms,
                    .cleanup_timeout_ms = cfg.Policy.cleanup_timeout_ms,
                    .cwd_dir = self.root.dir,
                }, cancel);
                // Preserve cleanup failure even if later JSON allocation would
                // fail. Runtime must stop accepting work in this case.
                if (result.cleanup_failed) return .{
                    .command_started = launched,
                    .text = "Command cleanup could not be confirmed. A child may remain alive or unreaped; side effects are not rolled back. Stop and inspect before continuing.",
                    .is_error = true,
                    .cleanup_failed = true,
                    .canceled = result.canceled,
                    .truncated = true,
                };

                // 输出以 UTF-8 转义表示：非法字节写成 \xHH，字面反斜杠加倍，模型可无歧义地解读。
                try j.put(a, &value, "output_encoding", j.str(bash_output_encoding));
                const truncated = try putBashResult(a, &value, result, .borrow, result.term);
                if (capture.guard != null and truncated and !result.canceled and !cancel.isRequested()) self.attachOutputRef(a, &value, &capture, b.command);
                const exited_ok = if (result.term) |term| term == .exited and term.exited == 0 else false;
                return .{
                    .text = try j.encode(a, value),
                    .is_error = result.timed_out or result.canceled or !exited_ok,
                    .command_started = launched,
                    .command_timed_out = result.timed_out,
                    .test_passed = if (launched and !result.timed_out and !result.canceled and result.term != null and result.term.? == .exited and
                        @import("../util/line_stats.zig").isTestCommand(b.command)) exited_ok else null,
                    .search_count = if (exited_ok and !truncated and !result.timed_out and !result.canceled)
                        observations.searchLines(b.command, result.stdout)
                    else
                        null,
                    .canceled = result.canceled,
                    .truncated = truncated,
                    .cleanup_failed = result.cleanup_failed,
                };
            },

            // topic/content 在 parse 中已校验存在，这里的 .? 不会失败。
            .memory => |m| switch (m.action) {
                .list => {
                    const limit: usize = if (m.limit) |page_limit| @intCast(page_limit) else mem.default_list_limit;
                    const page = try self.memory.listPage(a, @intCast(m.offset), limit);
                    const core = try self.memory.coreSnapshot(a);
                    const snapshot = if (core.len == 0) blk: {
                        a.free(core);
                        break :blk page.text;
                    } else if (page.text.len == 0) blk: {
                        a.free(page.text);
                        break :blk core;
                    } else blk: {
                        const joined = std.fmt.allocPrint(a, "{s}\n\n{s}", .{ core, page.text }) catch |err| {
                            a.free(core);
                            a.free(page.text);
                            return err;
                        };
                        a.free(core);
                        a.free(page.text);
                        break :blk joined;
                    };
                    if (self.diagnostic_path_guard) |guard| if (guard.contains(snapshot)) {
                        a.free(snapshot);
                        return error.SensitiveMemoryMaterial;
                    };
                    try j.put(a, &value, "current_snapshot", j.str(snapshot));
                    try j.put(a, &value, "total", try j.number(page.total));
                    try j.put(a, &value, "offset", try j.number(page.offset));
                    try j.put(a, &value, "count", try j.number(page.count));
                    if (page.offset + page.count < page.total)
                        try j.put(a, &value, "next_offset", try j.number(page.offset + page.count))
                    else
                        try j.put(a, &value, "next_offset", .null);
                },

                .stats, .search => {
                    var arena = std.heap.ArenaAllocator.init(a);
                    defer arena.deinit();
                    const temp = arena.allocator();
                    const index = try memory_index.Index.load(self.memory, temp, a, false);
                    if (m.action == .stats) return .{ .text = try std.json.Stringify.valueAlloc(a, index.stats, .{}) };
                    const hits = try knowledge.rank(temp, index, m.query.?, false);
                    const q = @import("memory_terms.zig").Query.parse(m.query.?);
                    const Record = struct { topic: []const u8, excerpt: []const u8, category: memory_index.Category, stale: bool };
                    var result: std.ArrayList(Record) = .empty;
                    for (hits) |hit| {
                        if (result.items.len >= (m.limit orelse 5)) break;
                        const entry = try self.memory.readReference(temp, hit.doc.key) orelse continue;
                        if (memory_index.digest(entry.content) != hit.doc.digest) continue;
                        if (self.diagnostic_path_guard) |guard| if (guard.contains(entry.content) or guard.contains(hit.doc.key)) continue;
                        const focus = knowledge.matchOffset(&q, hit.doc.key, entry.content) orelse continue;
                        try result.append(temp, .{
                            .topic = try std.fmt.allocPrint(temp, "{s}.md", .{hit.doc.key}),
                            .excerpt = try knowledge.excerpt(temp, entry.content, 160, focus),
                            .category = hit.doc.kind,
                            .stale = hit.doc.stale(index.now),
                        });
                    }
                    return .{ .text = try std.json.Stringify.valueAlloc(a, .{ .matches = result.items }, .{}), .search_count = result.items.len };
                },
                .read => {
                    const content = (try self.memory.readVisible(a, m.topic.?)).content;
                    defer a.free(content);
                    if (self.diagnostic_path_guard) |guard| if (guard.contains(content) or guard.contains(m.topic.?)) return error.SensitiveMemoryMaterial;
                    const topic_file = try std.fmt.allocPrint(a, "{s}.md", .{m.topic.?});
                    defer a.free(topic_file);
                    const revision = mem.revision(content);
                    const encoded = try std.json.Stringify.valueAlloc(a, .{ .topic = topic_file, .content = content, .revision = @as([]const u8, &revision) }, .{});
                    self.memory_read = .{ .topic = mem.revision(m.topic.?), .revision = revision };
                    return .{ .text = encoded };
                },
                .write, .append, .update, .merge, .delete => {
                    const topic = m.topic.?;
                    try mem.validTopic(topic);
                    var scratch = std.heap.ArenaAllocator.init(a);
                    defer scratch.deinit();
                    const body = try m.body(scratch.allocator());
                    if (self.diagnostic_path_guard) |guard| if (guard.contains(body) or guard.contains(topic)) return error.SensitiveMemoryMaterial;
                    const last = if (self.memory_read) |*read| if (std.mem.eql(u8, &read.topic, &mem.revision(topic))) @as(?[]const u8, &read.revision) else null else null;
                    const topic_file = try std.fmt.allocPrint(scratch.allocator(), "{s}.md", .{topic});
                    const op: []const u8 = switch (m.action) {
                        .delete => "deleted",
                        .merge => "merged",
                        .update => "updated",
                        .append => "appended",
                        else => "written",
                    };
                    const encoded = try std.json.Stringify.valueAlloc(a, .{ .topic = topic_file, .operation = op }, .{});
                    errdefer a.free(encoded);
                    try self.memory.mutate(a, topic, .{
                        .action = switch (m.action) {
                            .write => .write,
                            .delete => .delete,
                            .append => .append,
                            .update => .update,
                            .merge => .merge,
                            else => unreachable,
                        },
                        .content = body,
                        .old_text = m.old_text,
                        .expected = m.revision orelse last,
                    });
                    if (last != null) self.memory_read = null;
                    return .{ .text = encoded };
                },
            },

            .background => |query| {
                const service = self.background orelse return error.BackgroundDisabled;
                // The ordinary-execution poison check above already returns
                // error.CleanupFailed when the service is unhealthy, matching
                // the documented fail-stop rule.
                if (cancel.isRequested()) return error.Canceled;
                const result = try service.control(a, query, cancel);
                // Stopping one service never cancels the current Q&A: the
                // service token is not propagated as parent Execution.canceled.
                return mapBackgroundResult(result, query.action != .stop);
            },
        }

        return .{ .text = try j.encode(a, value) };
    }

    fn mapChildResult(result: subagent.Result) Execution {
        return .{ .text = result.text, .agent = result.agent, .collection_id = result.collection_id, .is_error = result.is_error or result.canceled or result.cleanup_failed, .canceled = result.canceled and !result.cleanup_failed, .cleanup_failed = result.cleanup_failed, .truncated = result.truncated };
    }

    /// Background results are already bounded single-layer JSON and are never
    /// re-encoded, so a cleanup failure cannot be masked by a later allocation
    /// failure. Cleanup failure outranks cancellation. A management `stop`
    /// reports the stopped service's cancellation but must not mark the current
    /// Q&A call canceled; only start/list/status/logs interrupted by the parent
    /// token do.
    fn mapBackgroundResult(result: background.Result, propagate_canceled: bool) Execution {
        const cleanup = result.cleanup_failed;
        const canceled = propagate_canceled and result.canceled and !cleanup;
        return .{
            .text = result.text,
            .is_error = result.is_error or canceled or cleanup,
            .canceled = canceled,
            .truncated = result.truncated,
            .cleanup_failed = cleanup,
        };
    }
};

/// Blob-shaped command output is useless as context: one enormous line (a match
/// inside a binary checkpoint, a minified record) can fill the capture budget
/// with bytes the model cannot read. Keep a short, honest excerpt and state the
/// real size and how to narrow the query instead.
const condense_line_bytes = 8 * 1024;
const condense_head_bytes = 2 * 1024;
const condense_tail_bytes = 512;
const condense_binary_percent = 30;

const Condensed = struct { text: []const u8, applied: bool = false };
const bash_output_encoding = "utf8; unsafe bytes escaped as \\xHH; literal backslashes doubled";

/// Emit capture facts into the destination arena. `term` is the termination
/// the caller may publish; phase, cleanup precedence and launch belong to it.
fn putBashResult(a: std.mem.Allocator, object: *j.Value, result: process.Result, comptime text: enum { borrow, own }, term: ?std.process.Child.Term) !bool {
    var truncated = result.truncated;
    inline for (.{ "stdout", "stderr" }) |name| {
        const output = try condenseOutput(a, @field(result, name), @field(result, name ++ "_bytes"), result.truncated);
        // Condensing already allocated in the destination arena.
        const bytes = if (text == .own and !output.applied) try a.dupe(u8, output.text) else output.text;
        try j.put(a, object, name, j.str(bytes));
        truncated = truncated or output.applied;
    }
    try j.put(a, object, "stdout_bytes", try j.number(result.stdout_bytes));
    try j.put(a, object, "stderr_bytes", try j.number(result.stderr_bytes));
    try j.put(a, object, "truncated", .{ .bool = truncated });
    try j.put(a, object, "timed_out", .{ .bool = result.timed_out });
    try j.put(a, object, "canceled", .{ .bool = result.canceled });
    try j.put(a, object, "cleanup_failed", .{ .bool = result.cleanup_failed });
    if (term) |status| switch (status) {
        .exited => |code| try j.put(a, object, "exit_code", try j.number(code)),
        .signal => |signal| {
            try j.put(a, object, "signal", try j.number(@backingInt(signal)));
            if (process.signalName(signal)) |name| try j.put(a, object, "signal_name", j.str(name));
        },
        else => {},
    };
    return truncated;
}

/// One escaped token: "\\xHH", "\\\\", one multi-byte character, or one byte.
fn escapedTokenLen(text: []const u8) usize {
    const lead = text[0];
    if (lead == '\\') {
        if (text.len >= 4 and text[1] == 'x') return 4;
        return @min(text.len, 2);
    }
    if (lead >= 0xC0 and lead < 0xF8) {
        const want: usize = if (lead >= 0xF0) 4 else if (lead >= 0xE0) 3 else 2;
        var step: usize = 1;
        while (step < want and step < text.len and (text[step] & 0xC0) == 0x80) step += 1;
        return step;
    }
    return 1;
}

/// Last token boundary at or before `want`, never inside an escape sequence or a
/// multi-byte character.
fn boundaryBefore(text: []const u8, want: usize) usize {
    const limit = @min(want, text.len);
    var offset: usize = 0;
    var last: usize = 0;
    while (offset < limit) {
        const step = escapedTokenLen(text[offset..]);
        if (offset + step > limit) break;
        offset += step;
        last = offset;
    }
    return last;
}

/// First token boundary at or after `want`.
fn boundaryAfter(text: []const u8, want: usize) usize {
    var offset: usize = 0;
    while (offset < want and offset < text.len) offset += escapedTokenLen(text[offset..]);
    return @min(offset, text.len);
}

fn condenseOutput(a: std.mem.Allocator, text: []const u8, total_bytes: u64, truncated: bool) !Condensed {
    if (text.len <= condense_line_bytes) return .{ .text = text };
    var lines: usize = 1;
    var line_bytes: usize = 0;
    var longest: usize = 0;
    var escaped: usize = 0;
    var offset: usize = 0;
    while (offset < text.len) {
        const step = escapedTokenLen(text[offset..]);
        if (text[offset] == '\\') escaped += step;
        if (text[offset] == '\n') {
            lines += 1;
            longest = @max(longest, line_bytes);
            line_bytes = 0;
        } else line_bytes += step;
        offset += step;
    }
    longest = @max(longest, line_bytes);
    const binary = escaped * 100 / text.len >= condense_binary_percent;
    // Complete text-shaped output the caller asked for stays untouched; a capped
    // result with many lines already reads as head + marker + tail.
    if (!binary and !truncated) return .{ .text = text };
    if (!binary and lines > 4) return .{ .text = text };

    // A one-line blob is exactly where a fixed head/tail budget keeps the least
    // useful bytes, so it gets only the head (plus facts) instead.
    const head_bytes = condense_head_bytes;
    const tail_bytes: usize = if (binary or lines > 4) 0 else condense_tail_bytes;
    const head_end = boundaryBefore(text, head_bytes);
    const tail_start = if (tail_bytes == 0) text.len else boundaryAfter(text, text.len -| tail_bytes);
    const marker = if (binary)
        try std.fmt.allocPrint(a, "\n[... thin: {d} bytes, {d} lines, binary-like; showing first {d} bytes. Narrow with grep -c/-o or head -c]\n", .{ total_bytes, lines, head_end })
    else
        try std.fmt.allocPrint(a, "\n[... thin: {d} bytes, {d} lines, longest line {d} bytes; showing first {d} and last {d} bytes. Narrow with grep -c/-o or head -c]\n", .{ total_bytes, lines, longest, head_end, text.len - tail_start });
    return .{ .text = try std.mem.concat(a, u8, &.{ text[0..head_end], marker, text[tail_start..] }), .applied = true };
}

/// Small explicit environment, not a sandbox. HOME may still contain credentials
/// readable by the same OS user. Always remove the configured credential name,
/// even if it collides with an otherwise allowed variable.
/// 为 bash 构造最小环境：只保留白名单变量，并移除 secret_name 指定的凭据变量。
pub fn commandEnvironment(a: std.mem.Allocator, source: *const std.process.Environ.Map, secret_name: []const u8) !std.process.Environ.Map {
    return commandEnvironmentMany(a, source, &.{secret_name});
}

fn secretEnvironmentName(key: []const u8, names: []const []const u8) bool {
    for (names) |name| if (std.mem.eql(u8, key, name)) return true;
    return false;
}

/// Filter every configured provider's credential source BEFORE copying values.
/// Inactive providers must not leak a key even when its name is whitelisted.
pub fn commandEnvironmentMany(a: std.mem.Allocator, source: *const std.process.Environ.Map, secret_names: []const []const u8) !std.process.Environ.Map {
    var result = std.process.Environ.Map.init(a);
    errdefer result.deinit();

    // 白名单：只传递运行常见命令所需的变量，其余（如 API key）一律丢弃。
    const allowed = [_][]const u8{ "PATH", "HOME", "LANG", "LC_ALL", "LC_CTYPE", "TERM", "TMPDIR", "TZ" };
    for (allowed) |key| {
        if (secretEnvironmentName(key, secret_names)) continue;
        if (source.get(key)) |value| try result.put(key, value);
    }

    // PATH 缺失时补默认值；但若 PATH 本身就是凭据名，则不补，避免把它当成可用的 PATH。
    if (result.get("PATH") == null and !secretEnvironmentName("PATH", secret_names)) try result.put("PATH", "/usr/bin:/bin");
    return result;
}

// schema 顺序是对外契约，且每个 parameters_json 都必须是合法 JSON 对象。

// 参数必须严格校验（路径越界、版本缺失、未知字段等），保留动作类型。

// 即使凭据名与白名单中的变量重名，也必须从命令环境中移除，其他白名单变量保留。

// Records service calls without any process, filesystem or network work.
