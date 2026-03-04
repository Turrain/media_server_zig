const std = @import("std");
const jp = @import("utils/json_parser.zig");
const jt = @import("utils/json_tokenizer.zig");
const js = @import("utils/json_sax.zig");
const jd = @import("utils/json_decode.zig");
const jw = @import("utils/json_writer.zig");
const jh = @import("utils/json_helper.zig");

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
        var doc = try jp.Document.parse(allocator, json_sample, .{});
        doc.deinit();
    }
    const ns = timer.read();
    return @as(f64, @floatFromInt(ns)) / @as(f64, @floatFromInt(iterations));
}

fn benchToken(iterations: usize) !f64 {
    var timer = try std.time.Timer.start();
    var i: usize = 0;
    while (i < iterations) : (i += 1) {
        var s = jt.Scanner.init(json_sample);
        while (true) {
            const t = try s.next();
            if (t.kind == .eof) break;
        }
    }
    const ns = timer.read();
    return @as(f64, @floatFromInt(ns)) / @as(f64, @floatFromInt(iterations));
}

fn benchTokenFast(iterations: usize) !f64 {
    var timer = try std.time.Timer.start();
    var i: usize = 0;
    while (i < iterations) : (i += 1) {
        var s = jt.Scanner.initFast(json_sample);
        while (true) {
            const t = try s.next();
            if (t.kind == .eof) break;
        }
    }
    const ns = timer.read();
    return @as(f64, @floatFromInt(ns)) / @as(f64, @floatFromInt(iterations));
}

fn benchSax(iterations: usize) !f64 {
    const Handler = struct {
        c: usize = 0,
        pub fn onString(self: *@This(), _: []const u8) !void { self.c += 1; }
        pub fn onNumber(self: *@This(), _: []const u8) !void { self.c += 1; }
    };
    var h = Handler{};
    var timer = try std.time.Timer.start();
    var i: usize = 0;
    while (i < iterations) : (i += 1) {
        try js.parse(json_sample, &h);
    }
    const ns = timer.read();
    return @as(f64, @floatFromInt(ns)) / @as(f64, @floatFromInt(iterations));
}

fn benchSaxFast(iterations: usize) !f64 {
    const Handler = struct {
        c: usize = 0,
        pub fn onString(self: *@This(), _: []const u8) !void { self.c += 1; }
        pub fn onNumber(self: *@This(), _: []const u8) !void { self.c += 1; }
    };
    var h = Handler{};
    var timer = try std.time.Timer.start();
    var i: usize = 0;
    while (i < iterations) : (i += 1) {
        try js.parseFast(json_sample, &h);
    }
    const ns = timer.read();
    return @as(f64, @floatFromInt(ns)) / @as(f64, @floatFromInt(iterations));
}

fn benchDecode(iterations: usize, allocator: std.mem.Allocator) !f64 {
    var timer = try std.time.Timer.start();
    var i: usize = 0;
    while (i < iterations) : (i += 1) {
        const obj = try jd.decode(Sample, allocator, "{\"roomId\":\"r\",\"count\":7,\"enabled\":true,\"tags\":\"x\"}");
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
        const out = try jw.stringify(allocator, Obj{ .name = "x", .enabled = true, .n = 9 }, .{ .indent = 2 });
        allocator.free(out);
    }
    const ns = timer.read();
    return @as(f64, @floatFromInt(ns)) / @as(f64, @floatFromInt(iterations));
}

fn benchParseFields(iterations: usize) !f64 {
    var timer = try std.time.Timer.start();
    var i: usize = 0;
    while (i < iterations) : (i += 1) {
        var fields = [_]jh.Field{
            .{ .key = "roomId", .typ = .string },
            .{ .key = "count", .typ = .u32 },
            .{ .key = "enabled", .typ = .boolean },
        };
        try jh.parseFields("{\"roomId\":\"bench-room\",\"count\":12345,\"enabled\":true,\"nested\":{\"k\":\"v\"}}", fields[0..]);
    }
    const ns = timer.read();
    return @as(f64, @floatFromInt(ns)) / @as(f64, @floatFromInt(iterations));
}

fn benchParseConsumeFast(iterations: usize) !f64 {
    var timer = try std.time.Timer.start();
    var i: usize = 0;
    while (i < iterations) : (i += 1) {
        const out = try jh.parseConsumeFast("{\"producerId\":12345}");
        if (out.producer_id == null) return error.InvalidNumber;
    }
    const ns = timer.read();
    return @as(f64, @floatFromInt(ns)) / @as(f64, @floatFromInt(iterations));
}

fn benchParseJoinFast(iterations: usize) !f64 {
    var timer = try std.time.Timer.start();
    var i: usize = 0;
    while (i < iterations) : (i += 1) {
        const out = try jh.parseJoinRoomFast("{\"peerId\":\"peer-1\",\"displayName\":\"Alice\"}");
        if (out.peer_id == null) return error.InvalidJson;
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
    var token_runs: [bench_repeats]f64 = undefined;
    var token_fast_runs: [bench_repeats]f64 = undefined;
    var sax_runs: [bench_repeats]f64 = undefined;
    var sax_fast_runs: [bench_repeats]f64 = undefined;
    var decode_runs: [bench_repeats]f64 = undefined;
    var write_runs: [bench_repeats]f64 = undefined;
    var parse_fields_runs: [bench_repeats]f64 = undefined;
    var parse_consume_fast_runs: [bench_repeats]f64 = undefined;
    var parse_join_fast_runs: [bench_repeats]f64 = undefined;
    for (0..bench_repeats) |i| {
        parse_runs[i] = try benchParse(iterations, allocator);
        token_runs[i] = try benchToken(iterations);
        token_fast_runs[i] = try benchTokenFast(iterations);
        sax_runs[i] = try benchSax(iterations);
        sax_fast_runs[i] = try benchSaxFast(iterations);
        decode_runs[i] = try benchDecode(iterations, allocator);
        write_runs[i] = try benchWrite(iterations, allocator);
        parse_fields_runs[i] = try benchParseFields(iterations);
        parse_consume_fast_runs[i] = try benchParseConsumeFast(iterations);
        parse_join_fast_runs[i] = try benchParseJoinFast(iterations);
    }

    std.debug.print("json-bench iterations={d}\n", .{iterations});
    printStat("parse_dom_ns", parse_runs);
    printStat("scan_tokens_ns", token_runs);
    printStat("scan_tokens_fast_ns", token_fast_runs);
    printStat("sax_ns", sax_runs);
    printStat("sax_fast_ns", sax_fast_runs);
    printStat("decode_struct_ns", decode_runs);
    printStat("write_json_ns", write_runs);
    printStat("parse_fields_ns", parse_fields_runs);
    printStat("parse_consume_fast_ns", parse_consume_fast_runs);
    printStat("parse_join_fast_ns", parse_join_fast_runs);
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
