//! Unauthenticated checkpoint framing. v3 uses magic[8], version 3,
//! selection length u32 LE, payload length u64 LE, then selection and payload.
//! Existing v2 frames use a u32 payload length and remain readable.
//! Framing grants no trust.
const std = @import("std");
const selections = @import("selection.zig");
const ids = @import("session_id.zig");
const checkpoint = @import("../core/checkpoint.zig");
const cfg = @import("../core/config.zig");
const Title = @import("../core/session_metadata.zig").Title;
const Message = @import("../core/protocol.zig").Message;
const magic = "THINRSM\x00";
const header_v2_bytes = 17;
const header_bytes = 21;

/// Owned selection plus borrowed payload/wire. No authentication or key binding.
pub const Envelope = struct {
    selection: selections.Snapshot,
    payload: []const u8,
    wire: []const u8,
};

fn totalSize(selection_len: usize, payload_len: usize) !usize {
    if (selection_len == 0 or selection_len > selections.max_bytes or payload_len == 0) return error.InvalidResumeLength;
    const prefix = std.math.add(usize, header_bytes, selection_len) catch return error.InvalidResumeLength;
    return std.math.add(usize, prefix, payload_len) catch return error.InvalidResumeLength;
}

fn shallowMetadata(bytes: []const u8) !void {
    var depth: usize = 0;
    var quoted = false;
    var escaped = false;
    for (bytes) |byte| {
        if (quoted) {
            if (escaped) escaped = false else if (byte == '\\') escaped = true else if (byte == '"') quoted = false;
            continue;
        }
        switch (byte) {
            '"' => quoted = true,
            '[', ']' => return error.InvalidResumeSelection,
            '{' => {
                if (depth != 0) return error.InvalidResumeSelection;
                depth = 1;
            },
            '}' => {
                if (depth != 1) return error.InvalidResumeSelection;
                depth = 0;
            },
            else => {},
        }
    }
    if (depth != 0 or quoted or escaped) return error.InvalidResumeSelection;
}

fn parseSelection(a: std.mem.Allocator, bytes: []const u8) !selections.Snapshot {
    if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidResumeSelection;
    try shallowMetadata(bytes);
    return selections.parse(a, bytes) catch |err| return if (err == error.OutOfMemory) err else error.InvalidResumeSelection;
}

fn checkPayload(a: std.mem.Allocator, bytes: []const u8) !void {
    const parsed = try checkpoint.decode(a, bytes);
    parsed.deinit();
}

pub fn encode(a: std.mem.Allocator, id: ids.Id, selection: *const selections.Snapshot, payload: []const u8) ![]u8 {
    try checkPayload(a, payload);
    return encodeUnchecked(a, id, selection, payload);
}

/// Save-path variant: the caller already validated/encoded the checkpoint payload.
pub fn encodeUnchecked(a: std.mem.Allocator, id: ids.Id, selection: *const selections.Snapshot, payload: []const u8) ![]u8 {
    if (!ids.valid(id)) return error.InvalidSessionID;
    if (payload.len == 0) return error.InvalidResumeLength;
    if (selection.model_len == 0 or selection.model_len > selection.model_buffer.len or selection.provider_name_len > selection.provider_name_buffer.len) return error.InvalidResumeSelection;
    var metadata: [selections.max_bytes]u8 = undefined;
    var writer = std.Io.Writer.fixed(&metadata);
    selections.encode(&writer, selection) catch return error.InvalidResumeSelection;
    const selection_bytes = writer.buffered();
    _ = try parseSelection(a, selection_bytes);
    const bytes = try a.alloc(u8, try totalSize(selection_bytes.len, payload.len));
    @memcpy(bytes[0..8], magic);
    bytes[8] = 3;
    std.mem.writeInt(u32, bytes[9..13], @intCast(selection_bytes.len), .little);
    std.mem.writeInt(u64, bytes[13..21], @intCast(payload.len), .little);
    const end = header_bytes + selection_bytes.len;
    @memcpy(bytes[header_bytes..end], selection_bytes);
    @memcpy(bytes[end..], payload);
    return bytes;
}

pub fn inspect(a: std.mem.Allocator, bytes: []const u8, expected_id: ids.Id) !Envelope {
    const decoded = try decode(a, bytes, expected_id);
    defer decoded.state.deinit();
    return decoded.envelope;
}

/// The envelope borrows the frame; the validated state owns its arena.
pub const Decoded = struct { envelope: Envelope, state: std.json.Parsed(checkpoint.State) };

const Frame = struct { selection: []const u8, payload: []const u8 };

// A picker may have only the beginning of the file. Still check both
// declared lengths against the actual file size before inspecting any text.
fn frameParts(bytes: []const u8, file_size: usize) !Frame {
    if (bytes.len < header_v2_bytes) return error.InvalidResumeLength;
    if (!std.mem.eql(u8, bytes[0..8], magic)) return error.InvalidResumeMagic;
    const frame_header: usize = switch (bytes[8]) {
        2 => header_v2_bytes,
        3 => header_bytes,
        else => return error.InvalidResumeVersion,
    };
    if (bytes.len < frame_header) return error.InvalidResumeLength;
    const selection_len = std.mem.readInt(u32, bytes[9..13], .little);
    const payload_len = if (bytes[8] == 2) @as(u64, std.mem.readInt(u32, bytes[13..17], .little)) else std.mem.readInt(u64, bytes[13..21], .little);
    if (selection_len == 0 or selection_len > selections.max_bytes or payload_len == 0) return error.InvalidResumeLength;
    const payload_size = std.math.cast(usize, payload_len) orelse return error.InvalidResumeLength;
    const end = std.math.add(usize, frame_header, selection_len) catch return error.InvalidResumeLength;
    const total = std.math.add(usize, end, payload_size) catch return error.InvalidResumeLength;
    if (total != file_size or bytes.len < end) return error.InvalidResumeLength;
    return .{ .selection = bytes[frame_header..end], .payload = bytes[end..] };
}

/// Transient, read-only checks shared by automatic titles and explicit renames.
pub const TitleFilter = struct {
    environ: ?*const std.process.Environ.Map = null,
    config: ?*const cfg.Config = null,
    journal: ?*const @import("journal.zig").Journal = null,

    fn containsProviderKey(self: TitleFilter, title: []const u8, provider: cfg.Provider) bool {
        if (provider.codex_oauth) |oauth| {
            for ([_][]const u8{ oauth.access_token, oauth.refresh_token }) |token| {
                if (token.len != 0 and std.mem.find(u8, title, token) != null) return true;
            }
        }
        const key = provider.api_key orelse (if (provider.api_key_env.len == 0) return false else (self.environ orelse return false).get(provider.api_key_env) orelse return false);
        return key.len != 0 and std.mem.find(u8, title, key) != null;
    }

    pub fn containsSecret(self: TitleFilter, value: []const u8) bool {
        if (self.journal) |journal| if (journal.containsSecret(value)) return true;
        const config = self.config orelse return false;
        if (self.containsProviderKey(value, config.provider)) return true;
        if (config.registry) |registry| for (registry.providers) |provider| {
            if (self.containsProviderKey(value, provider.connection)) return true;
        };
        return false;
    }

    pub fn fromMessage(self: TitleFilter, message: Message) Title {
        if (message.role != .user or message.origin != .ordinary) return .{};
        for (message.blocks) |block| {
            if (block != .text) continue;
            const title = Title.fromText(block.text);
            if (title.len == 0) continue;
            // Check both forms so clipping a long key or normalizing whitespace
            // cannot carry a credential into a separate file or picker row.
            if (self.containsSecret(block.text) or self.containsSecret(title.text())) continue;
            if (@import("next_suggestion.zig").sensitive(title.text(), &.{})) continue;
            return Title.parse(title.text()) catch continue;
        }
        return .{};
    }
};

/// Read a display hint from a bounded prefix, without decoding later turns.
/// This does not validate the checkpoint for restoration or write any data.
pub fn previewTitle(a: std.mem.Allocator, bytes: []const u8, file_size: usize, filter: TitleFilter) !Title {
    const parts = try frameParts(bytes, file_size);
    var wiping = cfg.WipingAllocator{ .backing = a };
    var arena = std.heap.ArenaAllocator.init(wiping.allocator());
    defer arena.deinit();
    const scratch = arena.allocator();
    var scanner = std.json.Scanner.initCompleteInput(scratch, parts.payload);
    defer scanner.deinit();
    const opts: std.json.ParseOptions = .{ .allocate = .alloc_if_needed, .max_value_len = parts.payload.len };
    if (try scanner.next() != .object_begin) return .{};
    while (try scanner.peekNextTokenType() == .string) {
        const name = try std.json.innerParse([]const u8, scratch, &scanner, opts);
        if (!std.mem.eql(u8, name, "messages")) {
            try scanner.skipValue();
            continue;
        }
        if (try scanner.next() != .array_begin) return .{};
        while (try scanner.peekNextTokenType() == .object_begin) {
            const message = try std.json.innerParse(Message, scratch, &scanner, opts);
            const title = filter.fromMessage(message);
            if (title.len != 0) return title;
        }
        break;
    }
    return .{};
}

pub fn decode(a: std.mem.Allocator, bytes: []const u8, expected_id: ids.Id) !Decoded {
    if (!ids.valid(expected_id)) return error.InvalidSessionID;
    const parts = try frameParts(bytes, bytes.len);
    const selection = try parseSelection(a, parts.selection);
    return .{
        .envelope = .{ .selection = selection, .payload = parts.payload, .wire = bytes },
        .state = try checkpoint.decode(a, parts.payload),
    };
}
