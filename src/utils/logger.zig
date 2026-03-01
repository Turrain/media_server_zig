const std = @import("std");

pub const log = std.log.scoped(.media_server);

pub fn info(comptime fmt: []const u8, args: anytype) void {
    log.info(fmt, args);
}

pub fn err(comptime fmt: []const u8, args: anytype) void {
    log.err(fmt, args);
}

pub fn debug(comptime fmt: []const u8, args: anytype) void {
    log.debug(fmt, args);
}

pub fn warn(comptime fmt: []const u8, args: anytype) void {
    log.warn(fmt, args);
}
