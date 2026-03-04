const std = @import("std");

pub const Options = struct {
    indent: usize = 0,
};

pub fn stringify(allocator: std.mem.Allocator, value: anytype, options: Options) ![]u8 {
    var list: std.ArrayListUnmanaged(u8) = .empty;
    errdefer list.deinit(allocator);
    // Most signaling JSON payloads are small; reserve upfront to avoid growth churn.
    try list.ensureTotalCapacity(allocator, 256);
    try writeValue(list.writer(allocator), value, options, 0);
    return list.toOwnedSlice(allocator);
}

pub fn writeValue(writer: anytype, value: anytype, options: Options, level: usize) !void {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .bool => try writer.writeAll(if (value) "true" else "false"),
        .int, .comptime_int => try writer.print("{d}", .{value}),
        .float, .comptime_float => try writer.print("{d}", .{value}),
        .pointer => |p| {
            if (p.size == .slice and p.child == u8) {
                try writeString(writer, value);
            } else if (p.size == .slice) {
                try writer.writeByte('[');
                for (value, 0..) |item, i| {
                    if (i > 0) try writer.writeByte(',');
                    if (options.indent > 0) {
                        try writer.writeByte('\n');
                        try writeIndent(writer, options.indent * (level + 1));
                    }
                    try writeValue(writer, item, options, level + 1);
                }
                if (options.indent > 0 and value.len > 0) {
                    try writer.writeByte('\n');
                    try writeIndent(writer, options.indent * level);
                }
                try writer.writeByte(']');
            } else return error.UnsupportedType;
        },
        .optional => {
            if (value == null) {
                try writer.writeAll("null");
            } else {
                try writeValue(writer, value.?, options, level);
            }
        },
        .@"struct" => |s| {
            try writer.writeByte('{');
            inline for (s.fields, 0..) |f, i| {
                if (i > 0) try writer.writeByte(',');
                if (options.indent > 0) {
                    try writer.writeByte('\n');
                    try writeIndent(writer, options.indent * (level + 1));
                }
                try writeString(writer, f.name);
                try writer.writeByte(':');
                if (options.indent > 0) try writer.writeByte(' ');
                try writeValue(writer, @field(value, f.name), options, level + 1);
            }
            if (options.indent > 0 and s.fields.len > 0) {
                try writer.writeByte('\n');
                try writeIndent(writer, options.indent * level);
            }
            try writer.writeByte('}');
        },
        else => return error.UnsupportedType,
    }
}

fn writeString(writer: anytype, s: []const u8) !void {
    try writer.writeByte('"');
    // Short strings are faster with a simple byte loop.
    if (s.len <= 24) {
        for (s) |c| switch (c) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            else => try writer.writeByte(c),
        };
        try writer.writeByte('"');
        return;
    }

    // For longer strings, write contiguous segments and escape only special bytes.
    var i: usize = 0;
    var last: usize = 0;
    while (i < s.len) : (i += 1) {
        const esc = switch (s[i]) {
            '"' => "\\\"",
            '\\' => "\\\\",
            '\n' => "\\n",
            '\r' => "\\r",
            '\t' => "\\t",
            else => "",
        };
        if (esc.len == 0) continue;
        if (i > last) try writer.writeAll(s[last..i]);
        try writer.writeAll(esc);
        last = i + 1;
    }
    if (last < s.len) try writer.writeAll(s[last..]);
    try writer.writeByte('"');
}

fn writeIndent(writer: anytype, n: usize) !void {
    if (n <= 16) {
        var i: usize = 0;
        while (i < n) : (i += 1) try writer.writeByte(' ');
        return;
    }
    var pad: [32]u8 = undefined;
    @memset(&pad, ' ');
    var rem = n;
    while (rem > 0) {
        const chunk = @min(rem, pad.len);
        try writer.writeAll(pad[0..chunk]);
        rem -= chunk;
    }
}

test "json_writer_indent" {
    const Obj = struct { name: []const u8, enabled: bool, count: u32 };
    const out = try stringify(std.testing.allocator, Obj{ .name = "x", .enabled = true, .count = 2 }, .{ .indent = 2 });
    defer std.testing.allocator.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "\n") != null);
}
