//! Decode the small set of JSON types used by model tool schemas. Read tokens
//! once, into the call arena: std.json's default DTO parser also accepts byte
//! arrays as text, enum ordinals, and numeric strings or integral floats.
const std = @import("std");
const Scanner = std.json.Scanner;
const A = std.mem.Allocator;

/// A missing DTO field takes its declared default. Explicit null is different:
/// only the named properties whose schema includes null may accept it.
pub fn parse(comptime T: type, a: A, bytes: []const u8, comptime nullable: []const []const u8) !T {
    var s = Scanner.initCompleteInput(a, bytes);
    defer s.deinit();
    const result = try object(T, a, &s, nullable);
    if (try s.next() != .end_of_document) return error.UnexpectedToken;
    return result;
}

fn allowsNull(comptime name: []const u8, comptime nullable: []const []const u8) bool {
    for (nullable) |key| if (std.mem.eql(u8, name, key)) return true;
    return false;
}

fn object(comptime T: type, a: A, s: *Scanner, comptime nullable: []const []const u8) !T {
    if (try s.next() != .object_begin) return error.UnexpectedToken;
    const info = @typeInfo(T).@"struct";
    var result: T = undefined;
    var seen: [info.field_names.len]bool = @splat(false);
    while (try s.peekNextTokenType() != .object_end) {
        const key = try string(a, s, .alloc_if_needed);
        inline for (info.field_names, info.field_types, 0..) |name, FT, i| {
            if (std.mem.eql(u8, key, name)) {
                if (seen[i]) return error.DuplicateField;
                seen[i] = true;
                @field(result, name) = blk: {
                    if (comptime allowsNull(name, nullable)) {
                        if (try s.peekNextTokenType() == .null) {
                            _ = try s.next();
                            break :blk null;
                        }
                    }
                    break :blk try value(FT, a, s);
                };
                break;
            }
        } else return error.UnknownField;
    }
    _ = try s.next();
    inline for (info.field_names, info.field_types, info.field_attrs, 0..) |name, FT, attrs, i| {
        if (!seen[i]) @field(result, name) = attrs.defaultValue(FT) orelse return error.MissingField;
    }
    return result;
}

fn string(a: A, s: *Scanner, when: std.json.AllocWhen) ![]const u8 {
    if (try s.peekNextTokenType() != .string) return error.UnexpectedToken;
    return switch (try s.nextAllocMax(a, when, s.input.len)) {
        inline .string, .allocated_string => |text| text,
        else => unreachable,
    };
}

fn value(comptime T: type, a: A, s: *Scanner) !T {
    if (T == []const u8) return string(a, s, .alloc_always);
    switch (@typeInfo(T)) {
        .@"struct" => return object(T, a, s, &.{}),
        .optional => |opt| return try value(opt.child, a, s),
        .@"enum" => return std.meta.stringToEnum(T, try string(a, s, .alloc_if_needed)) orelse error.InvalidEnumTag,
        .bool => return switch (try s.next()) {
            .true => true,
            .false => false,
            else => error.UnexpectedToken,
        },
        .int => {
            // Complete input: the scanner supplies the entire JSON number.
            // Parse the source digits directly, never through f64 or i64.
            const token = try s.next();
            if (token != .number) return error.UnexpectedToken;
            return std.fmt.parseInt(T, token.number, 10) catch error.InvalidNumber;
        },
        .pointer => |ptr| {
            if (ptr.size != .slice) @compileError("unsupported tool argument pointer");
            if (try s.next() != .array_begin) return error.UnexpectedToken;
            var items: std.ArrayList(ptr.child) = .empty;
            while (try s.peekNextTokenType() != .array_end) try items.append(a, try value(ptr.child, a, s));
            _ = try s.next();
            return try items.toOwnedSlice(a);
        },
        else => @compileError("unsupported tool argument: " ++ @typeName(T)),
    }
}
