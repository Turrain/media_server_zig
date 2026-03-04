const std = @import("std");
const rtp_packet = @import("../rtp/packet.zig");
const codecs = @import("../rtp/codecs.zig");
const SeqManager = @import("../rtp/seq_manager.zig").SeqManager;

const log = std.log.scoped(.consumer);

pub const ConsumerStats = struct {
    packet_count: u64,
    byte_count: u64,
};

/// Callback type for sending packets out
pub const SendCallback = *const fn (data: []u8, len: *usize, ctx: *anyopaque) void;

/// SimpleConsumer forwards a single RTP stream from a Producer to a peer.
/// It rewrites SSRC and sequence numbers to present a clean stream to the consumer.
pub const SimpleConsumer = struct {
    id: u32,
    kind: codecs.MediaKind,
    producer_id: u32,
    mapped_ssrc: u32, // SSRC that the consumer sees
    payload_type: u7,
    paused: bool,
    seq_manager: SeqManager,
    stats: ConsumerStats,
    stats_enabled: bool,
    needs_keyframe: bool,
    send_cb: ?SendCallback,
    send_ctx: ?*anyopaque,

    pub fn init(id: u32, kind: codecs.MediaKind, producer_id: u32, mapped_ssrc: u32, payload_type: u7) SimpleConsumer {
        return .{
            .id = id,
            .kind = kind,
            .producer_id = producer_id,
            .mapped_ssrc = mapped_ssrc,
            .payload_type = payload_type,
            .paused = false,
            .seq_manager = SeqManager.init(),
            .stats = .{ .packet_count = 0, .byte_count = 0 },
            .stats_enabled = false,
            .needs_keyframe = true, // Always need keyframe when starting
            .send_cb = null,
            .send_ctx = null,
        };
    }

    pub fn setStatsEnabled(self: *SimpleConsumer, enabled: bool) void {
        self.stats_enabled = enabled;
    }

    /// Set the callback used to send packets to the consumer's transport
    pub fn setSendCallback(self: *SimpleConsumer, cb: SendCallback, ctx: *anyopaque) void {
        self.send_cb = cb;
        self.send_ctx = ctx;
    }

    /// Process an RTP packet from the producer and forward it to the consumer
    /// The packet buffer is copied and rewritten, then sent via the callback
    pub fn sendRtpPacket(self: *SimpleConsumer, pkt: *const rtp_packet.Packet) void {
        if (self.paused) return;
        const cb = self.send_cb orelse return;

        // If we need a keyframe (video), wait for one
        if (self.needs_keyframe and self.kind == .video) {
            if (!pkt.isKeyframe()) {
                self.seq_manager.drop();
                return;
            }
            self.needs_keyframe = false;
            log.debug("consumer {d}: received keyframe, starting forwarding", .{self.id});
        }

        // Rewrite sequence number
        const new_seq = self.seq_manager.input(pkt.header.sequence_number);

        // Copy once, rewrite in-place, then let transport SRTP-protect/send in-place.
        // Extra tail room avoids a second copy for SRTP auth tag expansion.
        var send_buf: [1500 + 64]u8 = undefined;
        var pkt_len: usize = pkt.buffer.len;
        if (pkt_len > send_buf.len) return;

        @memcpy(send_buf[0..pkt_len], pkt.buffer[0..pkt_len]);

        // Rewrite SSRC and sequence number in the copy
        std.mem.writeInt(u32, send_buf[8..12], self.mapped_ssrc, .big);
        std.mem.writeInt(u16, send_buf[2..4], new_seq, .big);

        // Optional per-consumer stats
        if (self.stats_enabled) {
            self.stats.packet_count += 1;
            self.stats.byte_count += pkt.payload_len;
        }

        // Send via callback
        cb(send_buf[0..], &pkt_len, self.send_ctx.?);
    }

    /// Request a keyframe (e.g., when consumer first subscribes or resumes)
    pub fn requestKeyframe(self: *SimpleConsumer) void {
        self.needs_keyframe = true;
    }

    /// Pause the consumer (stop forwarding)
    pub fn pause(self: *SimpleConsumer) void {
        self.paused = true;
    }

    /// Resume the consumer (start forwarding, will wait for keyframe for video)
    pub fn unpause(self: *SimpleConsumer) void {
        self.paused = false;
        if (self.kind == .video) {
            self.needs_keyframe = true;
        }
    }

    /// Sync sequence numbers for layer switching
    pub fn syncToNewStream(self: *SimpleConsumer, new_base_seq: u16) void {
        self.seq_manager.sync(new_base_seq);
    }
};

// --- Tests ---

test "consumer_basic_forwarding" {
    var consumer = SimpleConsumer.init(1, .audio, 10, 0xAABBCCDD, 111);
    consumer.setStatsEnabled(true);

    // Create an RTP packet
    var buf = [_]u8{
        0x80, 111,
        0x00, 0x01, // seq = 1
        0x00, 0x00, 0x00, 0xA0,
        0x12, 0x34, 0x56, 0x78, // original SSRC
        0xDE, 0xAD,
    };

    const pkt = try rtp_packet.Packet.parse(&buf);

    // No callback set — packet should be skipped.
    consumer.sendRtpPacket(&pkt);
    try std.testing.expectEqual(@as(u64, 0), consumer.stats.packet_count);
}

test "consumer_paused" {
    var consumer = SimpleConsumer.init(1, .audio, 10, 0xAA, 111);
    consumer.setStatsEnabled(true);
    consumer.pause();

    var buf = [_]u8{
        0x80, 111,
        0x00, 0x01,
        0x00, 0x00, 0x00, 0xA0,
        0x12, 0x34, 0x56, 0x78,
        0xFF,
    };

    const pkt = try rtp_packet.Packet.parse(&buf);
    consumer.sendRtpPacket(&pkt);

    // Should not have forwarded
    try std.testing.expectEqual(@as(u64, 0), consumer.stats.packet_count);
}

test "consumer_video_needs_keyframe" {
    const TestCtx = struct {
        fn send(_: []u8, _: *usize, _: *anyopaque) void {}
    };
    var dummy_ctx: u8 = 0;
    var consumer = SimpleConsumer.init(1, .video, 10, 0xAA, 96);
    consumer.setStatsEnabled(true);
    consumer.setSendCallback(TestCtx.send, @ptrCast(&dummy_ctx));

    // Non-keyframe VP8 packet (first payload byte bit 0 = 1 means not keyframe)
    var buf = [_]u8{
        0x80, 96,
        0x00, 0x01,
        0x00, 0x00, 0x00, 0xA0,
        0x12, 0x34, 0x56, 0x78,
        0x01, // VP8: not a keyframe (bit 0 = 1)
    };

    const pkt = try rtp_packet.Packet.parse(&buf);
    consumer.sendRtpPacket(&pkt);

    // Should drop because needs keyframe
    try std.testing.expectEqual(@as(u64, 0), consumer.stats.packet_count);

    // Now send a keyframe (bit 0 = 0)
    var kf_buf = [_]u8{
        0x80, 96,
        0x00, 0x02,
        0x00, 0x00, 0x00, 0xA0,
        0x12, 0x34, 0x56, 0x78,
        0x10, // VP8: keyframe (bit 0 = 0), S=1
    };

    const kf_pkt = try rtp_packet.Packet.parse(&kf_buf);
    consumer.sendRtpPacket(&kf_pkt);

    try std.testing.expectEqual(@as(u64, 1), consumer.stats.packet_count);
}

test "consumer_seq_rewriting_with_callback" {
    const TestCtx = struct {
        var last_ssrc: u32 = 0;
        var last_seq: u16 = 0;
        var call_count: usize = 0;

        fn send(data: []u8, _: *usize, _: *anyopaque) void {
            last_ssrc = std.mem.readInt(u32, data[8..12], .big);
            last_seq = std.mem.readInt(u16, data[2..4], .big);
            call_count += 1;
        }
    };

    TestCtx.call_count = 0;
    var dummy_ctx: u8 = 0;
    var consumer = SimpleConsumer.init(1, .audio, 10, 0xDEADBEEF, 111);
    consumer.setStatsEnabled(true);
    consumer.setSendCallback(TestCtx.send, @ptrCast(&dummy_ctx));

    // Send two packets
    var buf1 = [_]u8{ 0x80, 111, 0x00, 100, 0, 0, 0, 0, 0x11, 0x22, 0x33, 0x44, 0xFF };
    var buf2 = [_]u8{ 0x80, 111, 0x00, 101, 0, 0, 0, 0, 0x11, 0x22, 0x33, 0x44, 0xFF };

    // Fix seq bytes (big-endian)
    std.mem.writeInt(u16, buf1[2..4], 100, .big);
    std.mem.writeInt(u16, buf2[2..4], 101, .big);

    const pkt1 = try rtp_packet.Packet.parse(&buf1);
    consumer.sendRtpPacket(&pkt1);
    try std.testing.expectEqual(@as(u32, 0xDEADBEEF), TestCtx.last_ssrc);
    try std.testing.expectEqual(@as(u16, 100), TestCtx.last_seq);

    const pkt2 = try rtp_packet.Packet.parse(&buf2);
    consumer.sendRtpPacket(&pkt2);
    try std.testing.expectEqual(@as(u16, 101), TestCtx.last_seq);
    try std.testing.expectEqual(@as(usize, 2), TestCtx.call_count);
}
