//! Read-only POSIX completions. The project and HOME belong to the frontend's
//! current view; never substitute the process working directory or environment.
const std = @import("std");
const Dir = std.Io.Dir;
const Allocator = std.mem.Allocator;

// Bound directory walking, access probes, and menu size independently. Results
// are byte-sorted within the scanned window; huge directories may be partial.
const scan_limit = 2048;
const probe_limit = 128;
const result_limit = 64;

pub fn free(a: Allocator, items: [][]const u8) void {
    for (items) |item| a.free(item);
    a.free(items);
}

/// Also usable by the editor when validating a manually typed /cd argument.
pub fn textSafe(bytes: []const u8) bool {
    const view = std.unicode.Utf8View.init(bytes) catch return false;
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp < 0x20 or @import("../util/display_text.zig").displayCodepoint(cp) != cp) return false;
        switch (cp) {
            0xad, 0x600...0x605, 0x6dd, 0x70f, 0x890...0x891, 0x8e2, 0x180e => return false,
            0x200b...0x200d, 0x2060...0x2065, 0xfeff, 0xfff9...0xfffb => return false,
            0x110bd, 0x110cd, 0x13430...0x1343f, 0x1bca0...0x1bca3, 0x1d173...0x1d17a, 0xe0001, 0xe0020...0xe007f => return false,
            else => {},
        }
    }
    return true;
}

fn absolute(path: []const u8) bool {
    return std.fs.path.isAbsolute(path) and path.len < Dir.max_path_bytes and std.mem.findScalar(u8, path, 0) == null;
}

fn less(_: void, left: []const u8, right: []const u8) bool {
    return std.mem.lessThan(u8, left, right);
}

pub fn list(a: Allocator, io: std.Io, project: []const u8, home: ?[]const u8, partial: []const u8) ![][]const u8 {
    if (!absolute(project) or partial.len >= Dir.max_path_bytes or !textSafe(partial)) return error.InvalidPath;
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const temp = scratch.allocator();
    const tilde = std.mem.eql(u8, partial, "~");
    const use_home = tilde or std.mem.startsWith(u8, partial, "~/");
    const base = if (use_home) home orelse return &.{} else project;
    if (!absolute(base)) return &.{};

    const cut = if (std.mem.findScalarLast(u8, partial, '/')) |n| n + 1 else 0;
    const head = partial[0..cut]; // Copy these bytes verbatim, including ./ or repeated slashes.
    const prefix = partial[cut..];
    if (tilde) {
        const target = try std.fs.path.join(temp, &.{ base, "." });
        Dir.accessAbsolute(io, target, .{ .execute = true }) catch |err| switch (err) {
            error.Canceled => return err,
            else => return &.{},
        };
        const item = try a.dupe(u8, "~");
        errdefer a.free(item);
        return a.dupe([]const u8, &.{item});
    }
    const parent = if (std.fs.path.isAbsolute(head)) head else try std.fs.path.join(temp, &.{ base, if (use_home) std.mem.trimStart(u8, head[1..], "/") else head });
    const dir = Dir.openDirAbsolute(io, parent, .{ .iterate = true }) catch |err| switch (err) {
        error.Canceled => return err,
        else => return &.{},
    };
    defer dir.close(io);

    var names: std.ArrayList([]const u8) = .empty;
    // Exact dot components are navigation choices, never empty-prefix defaults.
    if (std.mem.eql(u8, prefix, ".") or std.mem.eql(u8, prefix, "..")) try names.append(temp, prefix);
    var it = dir.iterate();
    for (0..scan_limit) |_| {
        const entry = (try it.next(io)) orelse break;
        switch (entry.kind) {
            .directory, .sym_link, .unknown => {},
            else => continue,
        }
        const name = entry.name;
        if (!std.mem.startsWith(u8, name, prefix) or !textSafe(name)) continue;
        if (name[0] == '.' and (prefix.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, ".."))) continue;
        // A literal directory named ~ can only be selected with an explicit head (e.g. ./~).
        if (head.len == 0 and std.mem.eql(u8, name, "~")) continue;
        try names.append(temp, try temp.dupe(u8, name));
    }
    std.mem.sort([]const u8, names.items, {}, less);
    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |item| a.free(item);
        out.deinit(a);
    }
    for (names.items[0..@min(probe_limit, names.items.len)]) |name| {
        // The eventual /cd resolves the absolute path with a final "/.".
        const separator: usize = @intFromBool(!std.mem.endsWith(u8, parent, "/"));
        if (parent.len + separator + name.len + 2 >= Dir.max_path_bytes or head.len + name.len >= Dir.max_path_bytes) continue;
        // One dirfd-relative access to name/. verifies type, follows links,
        // and checks actual search permission (including execute-only dirs).
        var buf: [Dir.max_name_bytes + 2]u8 = undefined;
        const target = try std.fmt.bufPrint(&buf, "{s}/.", .{name});
        dir.access(io, target, .{ .execute = true }) catch |err| switch (err) {
            error.Canceled => return err,
            else => continue,
        };
        const spelling = try std.mem.concat(a, u8, &.{ head, name });
        errdefer a.free(spelling);
        try out.append(a, spelling);
        if (out.items.len == result_limit) break;
    }
    return out.toOwnedSlice(a);
}
