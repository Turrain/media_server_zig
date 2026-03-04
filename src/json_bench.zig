const std = @import("std");
const json = @import("utils/json.zig");

pub const std_options: std.Options = .{ .log_level = .err };
const bench_repeats = 5;

const Sample = struct {
    roomId: []u8,
    count: u32,
    enabled: bool,
    tags: []u8,
};

const json_sample =
    "{\"roomId\":\"bench-room\",\"count\":12345,\"enabled\":true,\"tags\":[\"a\",\"b\",\"c\"],\"nested\":{\"k\":\"v\",\"n\":42}}";

fn benchParse(iterations: usize, allocator: std.mem.Allocator) !f64 {
    var timer = try std.time.Timer.start();
    var i: usize = 0;
    while (i < iterations) : (i += 1) {
        var doc = try json.parse(allocator, json_sample, .{});
        doc.deinit();
    }
    const ns = timer.read();
    return @as(f64, @floatFromInt(ns)) / @as(f64, @floatFromInt(iterations));
}

fn benchDecode(iterations: usize, allocator: std.mem.Allocator) !f64 {
    var timer = try std.time.Timer.start();
    var i: usize = 0;
    while (i < iterations) : (i += 1) {
        const obj = try json.decode(Sample, allocator, "{\"roomId\":\"r\",\"count\":7,\"enabled\":true,\"tags\":\"x\"}");
        allocator.free(obj.roomId);
        allocator.free(obj.tags);
    }
    const ns = timer.read();
    return @as(f64, @floatFromInt(ns)) / @as(f64, @floatFromInt(iterations));
}

fn benchWrite(iterations: usize, allocator: std.mem.Allocator) !f64 {
    const Obj = struct { name: []const u8, enabled: bool, n: u32 };
    var timer = try std.time.Timer.start();
    var i: usize = 0;
    while (i < iterations) : (i += 1) {
        const out = try json.stringify(allocator, Obj{ .name = "x", .enabled = true, .n = 9 }, .{ .indent = 2 });
        allocator.free(out);
    }
    const ns = timer.read();
    return @as(f64, @floatFromInt(ns)) / @as(f64, @floatFromInt(iterations));
}

const FastConsume = struct { producer_id: ?u32 = null };

fn benchParseFastConsume(iterations: usize) !f64 {
    var timer = try std.time.Timer.start();
    var i: usize = 0;
    while (i < iterations) : (i += 1) {
        const out = try json.parseFast(FastConsume, "{\"producerId\":12345}");
        if (out.producer_id == null) return error.InvalidNumber;
    }
    const ns = timer.read();
    return @as(f64, @floatFromInt(ns)) / @as(f64, @floatFromInt(iterations));
}

const FastJoin = struct {
    peer_id: ?[]const u8 = null,
    display_name: ?[]const u8 = null,
};

fn benchParseFastJoin(iterations: usize) !f64 {
    var timer = try std.time.Timer.start();
    var i: usize = 0;
    while (i < iterations) : (i += 1) {
        const out = try json.parseFast(FastJoin, "{\"peerId\":\"peer-1\",\"displayName\":\"Alice\"}");
        if (out.peer_id == null) return error.InvalidJson;
    }
    const ns = timer.read();
    return @as(f64, @floatFromInt(ns)) / @as(f64, @floatFromInt(iterations));
}

fn benchStreamingWriter(iterations: usize) !f64 {
    var timer = try std.time.Timer.start();
    var i: usize = 0;
    while (i < iterations) : (i += 1) {
        var buf: [256]u8 = undefined;
        var stream = std.io.fixedBufferStream(&buf);
        var w = json.streamingWriter(stream.writer());
        try w.beginObject();
        try w.field("name", "bench");
        try w.field("count", @as(u32, 42));
        try w.field("active", true);
        try w.endObject();
    }
    const ns = timer.read();
    return @as(f64, @floatFromInt(ns)) / @as(f64, @floatFromInt(iterations));
}

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var iterations: usize = 100_000;
    var args = try std.process.argsWithAllocator(allocator);
    defer args.deinit();
    _ = args.next();
    if (args.next()) |a| iterations = std.fmt.parseInt(usize, a, 10) catch iterations;

    var parse_runs: [bench_repeats]f64 = undefined;
    var decode_runs: [bench_repeats]f64 = undefined;
    var write_runs: [bench_repeats]f64 = undefined;
    var parse_consume_fast_runs: [bench_repeats]f64 = undefined;
    var parse_join_fast_runs: [bench_repeats]f64 = undefined;
    var streaming_writer_runs: [bench_repeats]f64 = undefined;
    for (0..bench_repeats) |i| {
        parse_runs[i] = try benchParse(iterations, allocator);
        decode_runs[i] = try benchDecode(iterations, allocator);
        write_runs[i] = try benchWrite(iterations, allocator);
        parse_consume_fast_runs[i] = try benchParseFastConsume(iterations);
        parse_join_fast_runs[i] = try benchParseFastJoin(iterations);
        streaming_writer_runs[i] = try benchStreamingWriter(iterations);
    }

    std.debug.print("json-bench iterations={d}\n", .{iterations});
    printStat("parse_dom_ns", parse_runs);
    printStat("decode_struct_ns", decode_runs);
    printStat("write_json_ns", write_runs);
    printStat("parse_consume_fast_ns", parse_consume_fast_runs);
    printStat("parse_join_fast_ns", parse_join_fast_runs);
    printStat("streaming_writer_ns", streaming_writer_runs);
}

fn printStat(name: []const u8, runs: [bench_repeats]f64) void {
    var sorted = runs;
    std.mem.sort(f64, &sorted, {}, struct {
        fn lessThan(_: void, a: f64, b: f64) bool {
            return a < b;
        }
    }.lessThan);

    const min = sorted[0];
    const med = sorted[bench_repeats / 2];
    const max = sorted[bench_repeats - 1];
    std.debug.print("  {s}_median={d:.1} min={d:.1} max={d:.1}\n", .{ name, med, min, max });
}
