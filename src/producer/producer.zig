const std = @import("std");
const rtp_packet = @import("../rtp/packet.zig");
const codecs = @import("../rtp/codecs.zig");
const NackGenerator = @import("../rtp/nack_generator.zig").NackGenerator;
const seq_manager = @import("../rtp/seq_manager.zig");

pub const ProducerStats = struct {
    packet_count: u64,
    byte_count: u64,
    last_seq: u16,
    last_timestamp: u32,
    jitter: f64,
    last_arrival_time: ?i128, // monotonic nanoseconds
    last_rtp_timestamp: ?u32,
    clock_rate: u32,
};

/// Simulcast layer info
pub const SimulcastLayer = struct {
    ssrc: u32,
    rid: ?[]const u8, // e.g., "q", "h", "f" or "low", "mid", "high"
    spatial_layer: u8, // 0=low, 1=mid, 2=high
    active: bool,
    stats: ProducerStats,
};

/// Producer receives RTP from a remote peer and registers with a Router
pub const Producer = struct {
    id: u32,
    kind: codecs.MediaKind,
    ssrc: u32, // primary SSRC (or first layer for simulcast)
    payload_type: u7,
    clock_rate: u32,
    paused: bool,
    stats: ProducerStats,
    nack_gen: NackGenerator,
    allocator: std.mem.Allocator,
    // Simulcast support
    simulcast: bool,
    layers: [3]?SimulcastLayer, // up to 3 simulcast layers
    layer_count: u8,
    // Optional loss recovery tracking (NACK + packet history).
    // Disabled by default until RTCP/NACK feedback path is wired.
    loss_tracking_enabled: bool,
    // Optional detailed timing/jitter stats.
    // Disabled by default to keep RTP hot-path lightweight.
    detailed_stats_enabled: bool,
    // Packet history for NACK retransmission (circular buffer)
    packet_history: [256]?PacketHistoryEntry,
    history_index: u8,

    const PacketHistoryEntry = struct {
        seq: u16,
        data: [1500]u8,
        len: usize,
    };

    const empty_stats = ProducerStats{
        .packet_count = 0,
        .byte_count = 0,
        .last_seq = 0,
        .last_timestamp = 0,
        .jitter = 0,
        .last_arrival_time = null,
        .last_rtp_timestamp = null,
        .clock_rate = 0,
    };

    pub fn init(allocator: std.mem.Allocator, id: u32, kind: codecs.MediaKind, ssrc: u32, payload_type: u7, clock_rate: u32) Producer {
        return .{
            .id = id,
            .kind = kind,
            .ssrc = ssrc,
            .payload_type = payload_type,
            .clock_rate = clock_rate,
            .paused = false,
            .stats = .{
                .packet_count = 0,
                .byte_count = 0,
                .last_seq = 0,
                .last_timestamp = 0,
                .jitter = 0,
                .last_arrival_time = null,
                .last_rtp_timestamp = null,
                .clock_rate = clock_rate,
            },
            .nack_gen = NackGenerator.init(),
            .allocator = allocator,
            .simulcast = false,
            .layers = [_]?SimulcastLayer{null} ** 3,
            .layer_count = 0,
            .loss_tracking_enabled = false,
            .detailed_stats_enabled = false,
            .packet_history = [_]?PacketHistoryEntry{null} ** 256,
            .history_index = 0,
        };
    }

    pub fn setLossTracking(self: *Producer, enabled: bool) void {
        self.loss_tracking_enabled = enabled;
    }

    pub fn setDetailedStats(self: *Producer, enabled: bool) void {
        self.detailed_stats_enabled = enabled;
    }

    /// Add a simulcast layer to this producer
    pub fn addSimulcastLayer(self: *Producer, ssrc: u32, rid: ?[]const u8, spatial_layer: u8) void {
        if (self.layer_count >= 3) return;
        self.simulcast = true;
        self.layers[self.layer_count] = SimulcastLayer{
            .ssrc = ssrc,
            .rid = rid,
            .spatial_layer = spatial_layer,
            .active = true,
            .stats = empty_stats,
        };
        self.layer_count += 1;
    }

    /// Get the spatial layer index for an SSRC (for simulcast routing)
    pub fn getLayerBySsrc(self: *const Producer, ssrc: u32) ?u8 {
        for (0..self.layer_count) |i| {
            if (self.layers[i]) |layer| {
                if (layer.ssrc == ssrc) return @intCast(i);
            }
        }
        return null;
    }

    pub fn deinit(self: *Producer) void {
        self.nack_gen.deinit(self.allocator);
    }

    /// Process an incoming RTP packet
    pub fn receiveRtpPacket(self: *Producer, pkt: *const rtp_packet.Packet) void {
        if (self.paused) return;

        const seq = pkt.header.sequence_number;
        const ts = pkt.header.timestamp;

        // Update stats
        self.stats.packet_count += 1;
        self.stats.byte_count += pkt.payload_len;
        self.stats.last_seq = seq;
        self.stats.last_timestamp = ts;

        if (self.detailed_stats_enabled) {
            // Jitter calculation (RFC 3550 A.8)
            const now = std.time.nanoTimestamp();
            if (self.stats.last_arrival_time) |last_time| {
                if (self.stats.last_rtp_timestamp) |last_ts| {
                    const arrival_diff_ns = now - last_time;
                    const arrival_diff_s: f64 = @as(f64, @floatFromInt(arrival_diff_ns)) / 1_000_000_000.0;
                    const rtp_diff_ticks: f64 = @floatFromInt(@as(i64, @intCast(ts)) - @as(i64, @intCast(last_ts)));
                    const rtp_diff_s = rtp_diff_ticks / @as(f64, @floatFromInt(self.clock_rate));
                    const d = @abs(arrival_diff_s - rtp_diff_s) * @as(f64, @floatFromInt(self.clock_rate));
                    self.stats.jitter += (d - self.stats.jitter) / 16.0;
                }
            }
            self.stats.last_arrival_time = now;
            self.stats.last_rtp_timestamp = ts;
        }

        if (self.loss_tracking_enabled) {
            // Track for NACK generation
            self.nack_gen.processSeq(self.allocator, seq) catch return;
            // Store in packet history for retransmission
            self.storePacket(seq, pkt.buffer);
        }
    }

    fn storePacket(self: *Producer, seq: u16, data: []const u8) void {
        const len = @min(data.len, 1500);
        var entry = PacketHistoryEntry{
            .seq = seq,
            .data = undefined,
            .len = len,
        };
        @memcpy(entry.data[0..len], data[0..len]);
        self.packet_history[self.history_index] = entry;
        self.history_index +%= 1;
    }

    /// Look up a packet by sequence number for retransmission
    pub fn getPacketFromHistory(self: *const Producer, seq: u16) ?[]const u8 {
        for (&self.packet_history) |*entry_opt| {
            if (entry_opt.*) |*entry| {
                if (entry.seq == seq) {
                    return entry.data[0..entry.len];
                }
            }
        }
        return null;
    }

    /// Check if the given RTP packet is a keyframe
    pub fn isKeyframe(self: *const Producer, pkt: *const rtp_packet.Packet) bool {
        _ = self;
        return pkt.isKeyframe();
    }
};

// --- Tests ---

test "producer_receive_rtp" {
    var producer = Producer.init(std.testing.allocator, 1, .video, 0x12345678, 96, 90000);
    defer producer.deinit();

    // Create a minimal RTP packet
    var buf = [_]u8{
        0x80, 96,
        0x00, 0x01,
        0x00, 0x00, 0x00, 0xA0,
        0x12, 0x34, 0x56, 0x78,
        0xDE, 0xAD,
    };

    var pkt = try rtp_packet.Packet.parse(&buf);
    producer.receiveRtpPacket(&pkt);

    try std.testing.expectEqual(@as(u64, 1), producer.stats.packet_count);
    try std.testing.expectEqual(@as(u16, 1), producer.stats.last_seq);
}

test "producer_packet_history" {
    var producer = Producer.init(std.testing.allocator, 1, .audio, 0x11, 111, 48000);
    defer producer.deinit();
    producer.setLossTracking(true);

    var buf = [_]u8{
        0x80, 111,
        0x00, 0x0A, // seq=10
        0x00, 0x00, 0x03, 0xE8,
        0x00, 0x00, 0x00, 0x11,
        0xFF,
    };

    var pkt = try rtp_packet.Packet.parse(&buf);
    producer.receiveRtpPacket(&pkt);

    const hist = producer.getPacketFromHistory(10);
    try std.testing.expect(hist != null);
    try std.testing.expectEqual(@as(usize, buf.len), hist.?.len);
}
