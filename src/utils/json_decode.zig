const std = @import("std");
const jp = @import("json_parser.zig");
const jh = @import("json_helper.zig");

pub fn decode(comptime T: type, allocator: std.mem.Allocator, input: []const u8) !T {
    if (comptime canUseFastFlatStructDecode(T)) {
        if (try decodeFlatStructFast(T, allocator, input)) |v| return v;
    }
    var doc = try jp.Document.parse(allocator, input, .{});
    defer doc.deinit();
    return decodeValue(T, allocator, doc.root);
}

fn decodeValue(comptime T: type, allocator: std.mem.Allocator, v: *const jp.Value) !T {
    return switch (@typeInfo(T)) {
        .bool => v.asBool() orelse error.TypeMismatch,
        .int, .comptime_int => blk: {
            const i = v.asInt() orelse return error.TypeMismatch;
            break :blk @as(T, @intCast(i));
        },
        .float, .comptime_float => blk: {
            const f = v.asFloat() orelse return error.TypeMismatch;
            break :blk @as(T, @floatCast(f));
        },
        .pointer => |p| blk: {
            if (p.size == .slice and p.child == u8) {
                const s = v.asString() orelse return error.TypeMismatch;
                const copy = try allocator.alloc(u8, s.len);
                @memcpy(copy, s);
                break :blk copy;
            }
            if (p.size == .slice) {
                if (v.* != .array) return error.TypeMismatch;
                const arr = v.array;
                const out = try allocator.alloc(p.child, arr.len);
                for (arr, 0..) |item, i| out[i] = try decodeValue(p.child, allocator, item);
                break :blk out;
            }
            return error.UnsupportedType;
        },
        .optional => |o| {
            if (v.* == .null_) return null;
            const val = try decodeValue(o.child, allocator, v);
            return val;
        },
        .@"enum" => {
            const s = v.asString() orelse return error.TypeMismatch;
            return std.meta.stringToEnum(T, s) orelse error.InvalidEnum;
        },
        .@"struct" => |s| blk: {
            if (v.* != .object) return error.TypeMismatch;
            var out: T = undefined;
            var selected: [s.fields.len]?*const jp.Value = [_]?*const jp.Value{null} ** s.fields.len;
            // Select only the last value per field, then decode once to avoid repeated work/allocs.
            for (v.object.members) |m| {
                inline for (s.fields, 0..) |f, i| {
                    if (keyMatchesField(m.key, f.name)) {
                        selected[i] = m.value;
                        break;
                    }
                }
            }

            inline for (s.fields, 0..) |f, i| {
                if (selected[i]) |sv| {
                    @field(out, f.name) = try decodeValue(f.type, allocator, sv);
                } else {
                    if (f.default_value_ptr) |d| {
                        @field(out, f.name) = @as(*const f.type, @ptrCast(@alignCast(d))).*;
                    } else {
                        return error.MissingField;
                    }
                }
            }
            break :blk out;
        },
        else => error.UnsupportedType,
    };
}

fn canUseFastFlatStructDecode(comptime T: type) bool {
    const ti = @typeInfo(T);
    if (ti != .@"struct") return false;
    const s = ti.@"struct";
    inline for (s.fields) |f| {
        if (!isFastFieldType(f.type)) return false;
    }
    return true;
}

fn decodeFlatStructFast(comptime T: type, allocator: std.mem.Allocator, input: []const u8) !?T {
    const s = @typeInfo(T).@"struct";
    var fields: [s.fields.len]jh.Field = undefined;
    inline for (s.fields, 0..) |f, i| {
        const ftype = baseFieldType(f.type);
        fields[i] = .{
            .key = f.name,
            .typ = switch (@typeInfo(ftype)) {
                .bool => .boolean,
                .int => .u32, // gated by isFastFieldType
                .pointer => .string, // gated by isFastFieldType
                .@"enum" => .string, // gated by isFastFieldType
                else => unreachable,
            },
        };
    }

    jh.parseFields(input, fields[0..]) catch return null;

    var out: T = undefined;
    inline for (s.fields, 0..) |f, i| {
        if (fields[i].found) {
            switch (@typeInfo(f.type)) {
                .bool => @field(out, f.name) = fields[i].bool_value.?,
                .int => @field(out, f.name) = @as(f.type, @intCast(fields[i].u32_value.?)),
                .pointer => {
                    const src = fields[i].string_value.?;
                    const copy = try allocator.alloc(u8, src.len);
                    @memcpy(copy, src);
                    @field(out, f.name) = copy;
                },
                .@"enum" => {
                    const s_val = fields[i].string_value.?;
                    @field(out, f.name) = std.meta.stringToEnum(f.type, s_val) orelse return null;
                },
                .optional => |o| switch (@typeInfo(o.child)) {
                    .bool => @field(out, f.name) = fields[i].bool_value.?,
                    .int => @field(out, f.name) = @as(o.child, @intCast(fields[i].u32_value.?)),
                    .pointer => {
                        const src = fields[i].string_value.?;
                        const copy = try allocator.alloc(u8, src.len);
                        @memcpy(copy, src);
                        @field(out, f.name) = copy;
                    },
                    .@"enum" => {
                        const s_val = fields[i].string_value.?;
                        const e_val = std.meta.stringToEnum(o.child, s_val) orelse return null;
                        @field(out, f.name) = e_val;
                    },
                    else => unreachable,
                },
                else => unreachable,
            }
        } else {
            if (@typeInfo(f.type) == .optional) {
                @field(out, f.name) = null;
            } else if (f.default_value_ptr) |d| {
                @field(out, f.name) = @as(*const f.type, @ptrCast(@alignCast(d))).*;
            } else {
                return error.MissingField;
            }
        }
    }
    return out;
}

inline fn keyMatchesField(key: []const u8, comptime name: []const u8) bool {
    if (key.len != name.len) return false;
    if (name.len == 0) return true;
    if (key[0] != name[0]) return false;
    return std.mem.eql(u8, key, name);
}

fn baseFieldType(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .optional => |o| o.child,
        else => T,
    };
}

fn isFastFieldType(comptime T: type) bool {
    const b = baseFieldType(T);
    return switch (@typeInfo(b)) {
        .bool => true,
        .int => b == u32,
        .pointer => |p| p.size == .slice and p.child == u8,
        .@"enum" => true,
        else => false,
    };
}

test "json_decode_struct" {
    const Conf = struct {
        name: []u8,
        enabled: bool,
        count: u32,
    };
    const a = std.testing.allocator;
    const c = try decode(Conf, a, "{\"name\":\"room\",\"enabled\":true,\"count\":7}");
    defer a.free(c.name);
    try std.testing.expectEqualStrings("room", c.name);
    try std.testing.expect(c.enabled);
    try std.testing.expectEqual(@as(u32, 7), c.count);
}

test "json_decode_fast_struct_optional_enum" {
    const Mode = enum { audio, video };
    const Conf = struct {
        id: []u8,
        enabled: bool,
        count: u32,
        mode: Mode,
        note: ?[]u8 = null,
        selected: ?Mode = null,
    };

    const a = std.testing.allocator;
    const c = try decode(Conf, a, "{\"id\":\"x\",\"enabled\":true,\"count\":5,\"mode\":\"video\",\"selected\":\"audio\"}");
    defer a.free(c.id);
    if (c.note) |s| a.free(s);
    try std.testing.expectEqual(Mode.video, c.mode);
    try std.testing.expectEqual(Mode.audio, c.selected.?);
    try std.testing.expect(c.note == null);
}

test "json_decode_struct_duplicate_key_last_wins" {
    const Conf = struct {
        name: []u8,
        count: u32,
    };
    const a = std.testing.allocator;
    const c = try decode(Conf, a, "{\"name\":\"a\",\"name\":\"b\",\"count\":1}");
    defer a.free(c.name);
    try std.testing.expectEqualStrings("b", c.name);
}
