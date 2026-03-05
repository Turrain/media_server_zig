const std = @import("std");
const json = @import("utils/json.zig");

pub const std_options: std.Options = .{ .log_level = .err };
const bench_repeats = 5;

// ---- Small inline test data ----

const Sample = struct {
    roomId: []u8,
    count: u32,
    enabled: bool,
    tags: []u8,
};

const json_sample =
    "{\"roomId\":\"bench-room\",\"count\":12345,\"enabled\":true,\"tags\":[\"a\",\"b\",\"c\"],\"nested\":{\"k\":\"v\",\"n\":42}}";

// Real-world benchmark files are loaded at runtime from testdata/.

// ============================================================================
// Small-input benchmarks (original)
// ============================================================================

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

fn benchParseInto(iterations: usize, allocator: std.mem.Allocator) !f64 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var timer = try std.time.Timer.start();
    var i: usize = 0;
    while (i < iterations) : (i += 1) {
        _ = arena.reset(.retain_capacity);
        _ = try json.parseInto(arena.allocator(), json_sample, .{});
    }
    const ns = timer.read();
    return @as(f64, @floatFromInt(ns)) / @as(f64, @floatFromInt(iterations));
}

fn benchStringifyWriter(iterations: usize) !f64 {
    const Obj = struct { name: []const u8, enabled: bool, n: u32 };
    var timer = try std.time.Timer.start();
    var i: usize = 0;
    while (i < iterations) : (i += 1) {
        var buf: [512]u8 = undefined;
        var stream = std.io.fixedBufferStream(&buf);
        try json.stringifyWriter(stream.writer(), Obj{ .name = "x", .enabled = true, .n = 9 }, .{ .indent = 2 });
    }
    const ns = timer.read();
    return @as(f64, @floatFromInt(ns)) / @as(f64, @floatFromInt(iterations));
}

// ============================================================================
// Real-file benchmarks
// ============================================================================

/// Parse a large file with Document (new arena each time) — measures full alloc cycle.
fn benchFileDoc(data: []const u8, iterations: usize, allocator: std.mem.Allocator) !f64 {
    var timer = try std.time.Timer.start();
    var i: usize = 0;
    while (i < iterations) : (i += 1) {
        var doc = try json.parse(allocator, data, .{});
        doc.deinit();
    }
    const ns = timer.read();
    return @as(f64, @floatFromInt(ns)) / @as(f64, @floatFromInt(iterations));
}

/// Parse a large file with parseInto (reusable arena) — measures pure parse throughput.
fn benchFileInto(data: []const u8, iterations: usize, allocator: std.mem.Allocator) !f64 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var timer = try std.time.Timer.start();
    var i: usize = 0;
    while (i < iterations) : (i += 1) {
        _ = arena.reset(.retain_capacity);
        _ = try json.parseInto(arena.allocator(), data, .{});
    }
    const ns = timer.read();
    return @as(f64, @floatFromInt(ns)) / @as(f64, @floatFromInt(iterations));
}

fn loadTestFile(allocator: std.mem.Allocator, rel_path: []const u8) ![]u8 {
    // Resolve relative to the executable's directory, then fall back to cwd.
    const cwd = std.fs.cwd();
    return cwd.readFileAlloc(allocator, rel_path, 16 * 1024 * 1024) catch |e| {
        std.debug.print("warning: could not load {s}: {}\n", .{ rel_path, e });
        return e;
    };
}

// ============================================================================
// Main
// ============================================================================

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var iterations: usize = 100_000;
    var args = try std.process.argsWithAllocator(allocator);
    defer args.deinit();
    _ = args.next();
    if (args.next()) |a| iterations = std.fmt.parseInt(usize, a, 10) catch iterations;

    // Load real-world test files.
    const twitter_json = loadTestFile(allocator, "testdata/twitter.json") catch null;
    defer if (twitter_json) |d| allocator.free(d);
    const canada_json = loadTestFile(allocator, "testdata/canada.json") catch null;
    defer if (canada_json) |d| allocator.free(d);
    const citm_json = loadTestFile(allocator, "testdata/citm_catalog.json") catch null;
    defer if (citm_json) |d| allocator.free(d);

    // Adaptive iteration counts for large files.
    const file_iters = @max(iterations / 100, 50);

    // ---- Small-input benchmarks ----
    var parse_runs: [bench_repeats]f64 = undefined;
    var decode_runs: [bench_repeats]f64 = undefined;
    var write_runs: [bench_repeats]f64 = undefined;
    var parse_consume_fast_runs: [bench_repeats]f64 = undefined;
    var parse_join_fast_runs: [bench_repeats]f64 = undefined;
    var streaming_writer_runs: [bench_repeats]f64 = undefined;
    var parse_into_runs: [bench_repeats]f64 = undefined;
    var stringify_writer_runs: [bench_repeats]f64 = undefined;

    for (0..bench_repeats) |i| {
        parse_runs[i] = try benchParse(iterations, allocator);
        decode_runs[i] = try benchDecode(iterations, allocator);
        write_runs[i] = try benchWrite(iterations, allocator);
        parse_consume_fast_runs[i] = try benchParseFastConsume(iterations);
        parse_join_fast_runs[i] = try benchParseFastJoin(iterations);
        streaming_writer_runs[i] = try benchStreamingWriter(iterations);
        parse_into_runs[i] = try benchParseInto(iterations, allocator);
        stringify_writer_runs[i] = try benchStringifyWriter(iterations);
    }

    // ---- Real-file benchmarks ----
    const FileResult = struct {
        doc: [bench_repeats]f64,
        into: [bench_repeats]f64,
    };

    var twitter_res: ?FileResult = null;
    var canada_res: ?FileResult = null;
    var citm_res: ?FileResult = null;

    if (twitter_json) |data| {
        var r = FileResult{ .doc = undefined, .into = undefined };
        for (0..bench_repeats) |i| {
            r.doc[i] = try benchFileDoc(data, file_iters, allocator);
            r.into[i] = try benchFileInto(data, file_iters, allocator);
        }
        twitter_res = r;
    }
    if (canada_json) |data| {
        var r = FileResult{ .doc = undefined, .into = undefined };
        for (0..bench_repeats) |i| {
            r.doc[i] = try benchFileDoc(data, file_iters, allocator);
            r.into[i] = try benchFileInto(data, file_iters, allocator);
        }
        canada_res = r;
    }
    if (citm_json) |data| {
        var r = FileResult{ .doc = undefined, .into = undefined };
        for (0..bench_repeats) |i| {
            r.doc[i] = try benchFileDoc(data, file_iters, allocator);
            r.into[i] = try benchFileInto(data, file_iters, allocator);
        }
        citm_res = r;
    }

    // ---- Print results ----
    std.debug.print("\n=== Small-input benchmarks (iterations={d}) ===\n", .{iterations});
    printStat("parse_dom_ns", parse_runs);
    printStat("decode_struct_ns", decode_runs);
    printStat("write_json_ns", write_runs);
    printStat("parse_consume_fast_ns", parse_consume_fast_runs);
    printStat("parse_join_fast_ns", parse_join_fast_runs);
    printStat("streaming_writer_ns", streaming_writer_runs);
    printStat("parse_into_ns", parse_into_runs);
    printStat("stringify_writer_ns", stringify_writer_runs);

    std.debug.print("\n=== Real-file benchmarks (iterations={d}) ===\n", .{file_iters});

    if (twitter_res) |r| printFileStat("twitter.json", twitter_json.?.len, r.doc, r.into);
    if (canada_res) |r| printFileStat("canada.json", canada_json.?.len, r.doc, r.into);
    if (citm_res) |r| printFileStat("citm_catalog.json", citm_json.?.len, r.doc, r.into);

    if (twitter_res == null and canada_res == null and citm_res == null) {
        std.debug.print("  (no test files found — place twitter.json, canada.json, citm_catalog.json in testdata/)\n", .{});
    }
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

fn printFileStat(name: []const u8, size: usize, doc_runs: [bench_repeats]f64, into_runs: [bench_repeats]f64) void {
    var doc_sorted = doc_runs;
    var into_sorted = into_runs;
    std.mem.sort(f64, &doc_sorted, {}, struct {
        fn lessThan(_: void, a: f64, b: f64) bool {
            return a < b;
        }
    }.lessThan);
    std.mem.sort(f64, &into_sorted, {}, struct {
        fn lessThan(_: void, a: f64, b: f64) bool {
            return a < b;
        }
    }.lessThan);

    const doc_med = doc_sorted[bench_repeats / 2];
    const into_med = into_sorted[bench_repeats / 2];
    const size_f: f64 = @floatFromInt(size);
    const size_mb = size_f / (1024.0 * 1024.0);
    const doc_mbs = size_f / doc_med * 1000.0;
    const into_mbs = size_f / into_med * 1000.0;

    std.debug.print("  {s} ({d:.2} MB):\n", .{ name, size_mb });
    std.debug.print("    doc:  {d:.0} us  ({d:.0} MB/s)  min={d:.0} max={d:.0}\n", .{ doc_med / 1000.0, doc_mbs, doc_sorted[0] / 1000.0, doc_sorted[bench_repeats - 1] / 1000.0 });
    std.debug.print("    into: {d:.0} us  ({d:.0} MB/s)  min={d:.0} max={d:.0}\n", .{ into_med / 1000.0, into_mbs, into_sorted[0] / 1000.0, into_sorted[bench_repeats - 1] / 1000.0 });
}
