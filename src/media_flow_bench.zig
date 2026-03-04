const std = @import("std");
const RoomManager = @import("room/room.zig").RoomManager;
const rtp_packet = @import("rtp/packet.zig");

pub const std_options: std.Options = .{
    .log_level = .err,
};

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var packet_count: usize = 1_000_000;
    var args = try std.process.argsWithAllocator(allocator);
    defer args.deinit();
    _ = args.next();
    if (args.next()) |arg| {
        packet_count = std.fmt.parseInt(usize, arg, 10) catch packet_count;
    }

    var mgr = RoomManager.init(allocator);
    defer mgr.deinit();
    const room = try mgr.createRoom("bench-room");
    try room.addPeer("alice");
    try room.addPeer("bob");

    const producer_id = try room.createProducer("alice", .video, 96, 90000);
    const consumer_id = try room.createConsumer("bob", producer_id, .video, 96);
    const consumer = room.router.getConsumer(consumer_id).?;

    const Ctx = struct {
        packets: usize = 0,
        bytes: usize = 0,
        fn sink(data: []u8, len: *usize, ctx_ptr: *anyopaque) void {
            _ = data;
            const ctx: *@This() = @alignCast(@ptrCast(ctx_ptr));
            ctx.packets += 1;
            ctx.bytes += len.*;
        }
    };
    var cb_ctx = Ctx{};
    consumer.setSendCallback(Ctx.sink, @ptrCast(&cb_ctx));

    var buf = [_]u8{
        0x80, 96,
        0x00, 0x01,
        0x00, 0x00, 0x00, 0x01,
        0x00, 0x00, 0x03, 0xE8,
        0x10,
    };

    const start_ns = std.time.nanoTimestamp();
    var i: usize = 0;
    while (i < packet_count) : (i += 1) {
        std.mem.writeInt(u16, buf[2..4], @intCast(i % 65536), .big);
        std.mem.writeInt(u32, buf[4..8], @intCast(i), .big);

        var pkt = try rtp_packet.Packet.parse(&buf);
        _ = room.router.routeRtpPacket(&pkt);
    }
    const elapsed_ns: i128 = std.time.nanoTimestamp() - start_ns;

    const elapsed_s = @as(f64, @floatFromInt(elapsed_ns)) / 1_000_000_000.0;
    const pps = @as(f64, @floatFromInt(packet_count)) / @max(elapsed_s, 0.000_000_1);
    const ns_per_packet = @as(f64, @floatFromInt(elapsed_ns)) / @as(f64, @floatFromInt(packet_count));

    std.debug.print(
        "media-flow-bench packets={d} elapsed={d:.3}s pps={d:.0} ns_per_packet={d:.1} cb_packets={d} cb_bytes={d}\n",
        .{ packet_count, elapsed_s, pps, ns_per_packet, cb_ctx.packets, cb_ctx.bytes },
    );
}
