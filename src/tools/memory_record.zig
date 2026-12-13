//! Compatibility for the retired extractor's `.md` shards. It used the same
//! names as manual writes: a byte-identical historical frame has no provenance.
const std = @import("std");
const fs = @import("../platform/filesystem.zig");

// Not legal in any historical text body. Only manual writes that occupy a
// historical frame boundary need escaping; other Markdown stays plain text.
pub const manual_tag = "\x00thin-manual\n";
pub const Category = enum { preferences, project, environment, solutions, pitfalls };
const Identity = struct { category: Category, topic: []const u8 };

fn validTopic(topic: []const u8) bool {
    if (topic.len == 0 or topic.len > 40 or topic[0] == '-') return false;
    for (topic) |c| if (!std.ascii.isLower(c) and !std.ascii.isDigit(c) and c != '-') return false;
    return true;
}

fn writerIdentity(head: []const u8) ?Identity {
    const i = std.mem.find(u8, head, ": ") orelse return null;
    const cat = std.meta.stringToEnum(Category, head[0..i]) orelse return null;
    const rest = head[i + 2 ..];
    const topic = rest[0 .. std.mem.findScalar(u8, rest, ' ') orelse return null];
    return if (validTopic(topic)) .{ .category = cat, .topic = topic } else null;
}

const markers = [_][]const u8{ "<!-- thin-knowledge-v1 -->\n", "<!-- thin-knowledge-v2 -->\n", "<!-- thin-knowledge-v3 -->\n" };
const boundary_size = markers[0].len + 1;
const Boundary = struct { version: u8, len: usize };
fn boundary(after_title: []const u8) ?Boundary {
    const blank: usize = @intFromBool(std.mem.startsWith(u8, after_title, "\n"));
    for (markers, 1..) |marker, version| {
        if (std.mem.startsWith(u8, after_title[blank..], marker)) return .{ .version = @intCast(version), .len = blank + marker.len };
    }
    return null;
}

pub fn needsTag(content: []const u8) bool {
    const nl = std.mem.findScalar(u8, content, '\n') orelse return false;
    return boundary(content[nl + 1 ..]) != null;
}

pub const Metadata = struct { category: Category, created_ms: u64 };

pub const Shard = struct {
    file: std.Io.File,
    io: std.Io,
    size: usize,

    pub fn open(dir: *fs.Root, name: [:0]const u8) !Shard {
        const fd = fs.openAt(dir.dir.handle, name, .{ .NOFOLLOW = true, .CLOEXEC = true, .NONBLOCK = true }, 0);
        if (fd < 0) return fs.osError();
        errdefer fs.closeFd(fd);
        const file = fs.fileFromFd(fd);
        const stat = try file.stat(dir.io);
        if (stat.kind != .file) return error.NotRegularFile;
        return .{ .file = file, .io = dir.io, .size = std.math.cast(usize, stat.size) orelse return error.FileTooBig };
    }
    pub fn close(s: Shard) void {
        fs.closeFd(s.file.handle);
    }
    pub fn chunk(s: Shard, offset: usize, buf: []u8) ![]u8 {
        const dst = buf[0..@min(buf.len, s.size - offset)];
        if (try s.file.readPositionalAll(s.io, dst, offset) != dst.len) return error.FileChanged;
        return dst;
    }
    pub fn body(s: Shard, a: std.mem.Allocator, offset: usize) ![]u8 {
        const bytes = try a.alloc(u8, s.size - offset);
        errdefer a.free(bytes);
        _ = try s.chunk(offset, bytes);
        if ((try s.file.stat(s.io)).size != s.size) return error.FileChanged;
        try fs.validateText(bytes);
        return bytes;
    }
    pub fn rawOffset(s: Shard) !usize {
        var buf: [manual_tag.len]u8 = undefined;
        return if (std.mem.eql(u8, try s.chunk(0, &buf), manual_tag)) manual_tag.len else 0;
    }

    pub const View = union(enum) { raw: usize, decoded: []u8 };
    pub fn view(s: Shard, a: std.mem.Allocator, comptime project: Projection) !View {
        return s.inspect(a, project, null);
    }

    pub fn inspect(s: Shard, a: std.mem.Allocator, comptime project: Projection, metadata: ?*?Metadata) !View {
        var head_buf: [512]u8 = undefined;
        const head = try s.chunk(0, &head_buf);
        if (std.mem.startsWith(u8, head, manual_tag)) return .{ .raw = manual_tag.len };
        const writer = writerIdentity(head);
        var buf: [8192]u8 = undefined;
        var pos: usize = 0;
        var bytes: []const u8 = head;
        while (true) {
            if (std.mem.findScalar(u8, bytes, '\n')) |nl| {
                const after_title = pos + nl + 1;
                const frame = boundary(try s.chunk(after_title, buf[0..boundary_size])) orelse break;
                // The original writer emitted compact JSON in declaration order.
                // A damaged typed frame stays private; a quoted marker followed
                // by ordinary prose or arbitrary JSON isn't a damaged archive.
                const start = after_title + frame.len;
                const prefix = try s.chunk(start, buf[0..96]);
                const typed = writer != null and writerPrefix(frame.version, prefix);
                if (typed and frame.version < 3) return error.LegacyMemoryRecord;
                const content = decode(s, a, project, writer, frame.version, start, metadata) catch |err| switch (err) {
                    error.ConflictingWriterIdentity => return error.InvalidKnowledgeRecord,
                    error.InvalidKnowledgeRecord => if (typed) return err else break,
                    else => return err,
                };
                return .{ .decoded = content };
            }
            pos += bytes.len;
            if (pos == s.size) break;
            if (pos == head.len and writer == null) {
                // A non-writer preview must be followed by a complete JSON object.
                // Avoid scanning multi-MB single-line Markdown just to prove it isn't.
                const tail = try s.chunk(s.size -| 128, buf[0..128]);
                const trimmed = std.mem.trimEnd(u8, tail, " \r\n\t");
                if (trimmed.len != 0 and trimmed[trimmed.len - 1] != '}') break;
            }
            bytes = try s.chunk(pos, &buf);
        }
        return .{ .raw = 0 };
    }
};

fn writerPrefix(version: u8, bytes: []const u8) bool {
    const pre = "{\"schema\":";
    const mid = ",\"source\":\"";
    const start = pre.len + 1 + mid.len;
    return bytes.len >= start + 65 and std.mem.startsWith(u8, bytes, pre) and bytes[pre.len] == '0' + version and
        std.mem.startsWith(u8, bytes[pre.len + 1 ..], mid) and validId(bytes[start..][0..64]) and bytes[start + 64] == '"';
}
fn validId(id: []const u8) bool {
    if (id.len != 64) return false;
    for (id) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return false;
    return true;
}
pub const title_bytes = 512;
const Projection = enum { full, title, visible, discard_quote };

// JSON's streaming scanner checks UTF-8 and unescapes partial strings. Validate
// the complete content even off-page, but keep only what the caller will use.
fn Text(comptime project: Projection) type {
    return struct {
        bytes: []const u8,
        nonempty: bool,
        pub fn jsonParse(a: std.mem.Allocator, reader: anytype, _: std.json.ParseOptions) !@This() {
            var kept: std.ArrayList(u8) = .empty;
            var nonempty = false;
            var finished_title = false;
            while (true) {
                const token = try reader.next();
                const part: []const u8 = switch (token) {
                    .string, .partial_string => |p| p,
                    .partial_string_escaped_1 => |*p| p,
                    .partial_string_escaped_2 => |*p| p,
                    .partial_string_escaped_3 => |*p| p,
                    .partial_string_escaped_4 => |*p| p,
                    else => return error.UnexpectedToken,
                };
                nonempty = nonempty or part.len != 0;
                // quote was an opaque JSON string, never visible text.
                if (project != .discard_quote) for (part) |c| {
                    if (c == 127 or (c < 32 and c != '\r' and c != '\n' and c != '\t')) return error.UnexpectedToken;
                };
                switch (project) {
                    .visible, .discard_quote => {},
                    .full => try kept.appendSlice(a, part),
                    .title => if (!finished_title) {
                        const n = std.mem.findScalar(u8, part, '\n') orelse part.len;
                        try kept.appendSlice(a, part[0..@min(n, title_bytes - kept.items.len)]);
                        finished_title = n != part.len or kept.items.len == title_bytes;
                    },
                }
                if (token == .string) return .{ .bytes = kept.items, .nonempty = nonempty };
            }
        }
    };
}
fn Record(comptime project: Projection) type {
    return struct { schema: u8, source: []const u8, created_ms: u64, category: Category, topic: []const u8, content: Text(project) };
}
const Legacy = struct {
    schema: u8,
    source: []const u8,
    created_ms: u64,
    category: Category,
    topic: []const u8,
    content: Text(.visible),
    generation: u64,
    expires_at_ms: ?u64 = null,
    source_id: ?u16 = null,
    source_kind: ?enum { user, tool, assistant } = null,
    quote: ?Text(.discard_quote) = null,
};
fn decode(s: Shard, a: std.mem.Allocator, comptime project: Projection, writer: ?Identity, version: u8, start: usize, metadata: ?*?Metadata) ![]u8 {
    if (version < 3) return decodeAs(Legacy, s, a, writer, version, start, metadata);
    return decodeAs(Record(project), s, a, writer, version, start, metadata);
}
fn decodeAs(comptime T: type, s: Shard, a: std.mem.Allocator, writer: ?Identity, version: u8, start: usize, metadata: ?*?Metadata) ![]u8 {
    var buf: [8192]u8 = undefined;
    var file = s.file.reader(s.io, &buf);
    try file.seekTo(start);
    var json = std.json.Reader.init(a, &file.interface);
    defer json.deinit();
    // All remaining scalar fields in these writer DTOs are shorter than 96.
    const parsed = std.json.parseFromTokenSource(T, a, &json, .{ .max_value_len = 96 }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.ReadFailed => return file.err orelse error.ReadFailed,
        else => return error.InvalidKnowledgeRecord,
    };
    defer parsed.deinit();
    if ((try s.file.stat(s.io)).size != s.size) return error.FileChanged;
    const r = parsed.value;
    if (r.schema != version or !validTopic(r.topic) or !validId(r.source) or !r.content.nonempty) return error.InvalidKnowledgeRecord;
    if (T == Legacy) {
        if (version == 1 and (r.source_id == null or r.source_kind == null or r.quote == null)) return error.InvalidKnowledgeRecord;
        return error.LegacyMemoryRecord;
    }
    if (writer) |id| if (id.category != r.category or !std.mem.eql(u8, id.topic, r.topic)) return error.ConflictingWriterIdentity;
    if (metadata) |slot| slot.* = .{ .category = r.category, .created_ms = r.created_ms };
    return a.dupe(u8, r.content.bytes);
}
