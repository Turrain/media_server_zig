const std = @import("std");

const log = std.log.scoped(.transport_cc);

/// Maximum number of packets to track in the receive window
const MAX_PACKETS: usize = 2048;

/// Transport-wide sequence number and arrival time pair
const PacketArrival = struct {
    twcc_seq: u16,
    arrival_time_us: i64, // microseconds since some reference
    received: bool,
};

/// Tracks incoming packet arrival times for Transport-CC feedback generation.
/// Parses the transport-wide sequence number from RTP header extensions
/// and generates RTCP Transport-CC feedback packets.
pub const TransportCcReceiver = struct {
    // Circular buffer of packet arrivals indexed by twcc_seq % MAX_PACKETS
    arrivals: [MAX_PACKETS]PacketArrival,
    base_seq: u16, // first seq in current feedback window
    max_seq: u16, // highest received twcc seq
    initialized: bool,
    reference_time_us: i64,
    feedback_count: u8,

    pub fn init() TransportCcReceiver {
        return .{
            .arrivals = [_]PacketArrival{.{
                .twcc_seq = 0,
                .arrival_time_us = 0,
                .received = false,
            }} ** MAX_PACKETS,
            .base_seq = 0,
            .max_seq = 0,
            .initialized = false,
            .reference_time_us = 0,
            .feedback_count = 0,
        };
    }

    /// Record a packet arrival with its transport-wide sequence number
    pub fn onPacketReceived(self: *TransportCcReceiver, twcc_seq: u16, arrival_time_us: i64) void {
        if (!self.initialized) {
            self.initialized = true;
            self.base_seq = twcc_seq;
            self.max_seq = twcc_seq;
            self.reference_time_us = arrival_time_us;
        }

        const idx = @as(usize, twcc_seq) % MAX_PACKETS;
        self.arrivals[idx] = .{
            .twcc_seq = twcc_seq,
            .arrival_time_us = arrival_time_us,
            .received = true,
        };

        // Track max sequence
        const diff: i16 = @bitCast(twcc_seq -% self.max_seq);
        if (diff > 0) {
            self.max_seq = twcc_seq;
        }
    }

    /// Generate a Transport-CC RTCP feedback packet
    /// Returns the number of bytes written, or null if no feedback to send
    pub fn generateFeedback(self: *TransportCcReceiver, sender_ssrc: u32, media_ssrc: u32, buf: []u8) ?usize {
        if (!self.initialized) return null;
        if (buf.len < 24) return null;

        const packet_count = self.countPendingPackets();
        if (packet_count == 0) return null;

        var offset: usize = 0;

        // RTCP header: V=2, P=0, FMT=15 (transport-cc), PT=205 (RTPFB)
        buf[offset] = 0x80 | 15; // V=2, FMT=15
        buf[offset + 1] = 205; // PT = RTPFB
        // Length placeholder (will fill at end)
        offset += 4;

        // Sender SSRC
        std.mem.writeInt(u32, buf[offset..][0..4], sender_ssrc, .big);
        offset += 4;

        // Media SSRC
        std.mem.writeInt(u32, buf[offset..][0..4], media_ssrc, .big);
        offset += 4;

        // Base sequence number (16 bits)
        std.mem.writeInt(u16, buf[offset..][0..2], self.base_seq, .big);
        offset += 2;

        // Packet status count (16 bits)
        std.mem.writeInt(u16, buf[offset..][0..2], @intCast(packet_count), .big);
        offset += 2;

        // Reference time (24 bits, in 64us units)
        const ref_time_64us: i32 = @intCast(@divTrunc(self.reference_time_us, 64));
        buf[offset] = @truncate(@as(u32, @bitCast(ref_time_64us)) >> 16);
        buf[offset + 1] = @truncate(@as(u32, @bitCast(ref_time_64us)) >> 8);
        buf[offset + 2] = @truncate(@as(u32, @bitCast(ref_time_64us)));
        offset += 3;

        // Feedback packet count (8 bits)
        buf[offset] = self.feedback_count;
        self.feedback_count +%= 1;
        offset += 1;

        // Packet status chunks - use simple "run length" encoding
        // For simplicity, encode each packet as a 2-bit status in status vector chunks
        var status_offset = offset;
        var recv_delta_start = offset; // will be updated after status chunks
        var seq = self.base_seq;
        var remaining = packet_count;

        while (remaining > 0 and status_offset + 2 <= buf.len) {
            // Status vector chunk: type=1, symbol_size=0 (1-bit symbols), 14 symbols
            var chunk: u16 = 0x8000; // type bit = 1 (status vector)
            // symbol_size = 0 (1-bit: 0=not received, 1=received)

            const symbols_in_chunk = @min(remaining, 14);
            for (0..symbols_in_chunk) |i| {
                const s = seq +% @as(u16, @intCast(i));
                const idx = @as(usize, s) % MAX_PACKETS;
                if (self.arrivals[idx].received and self.arrivals[idx].twcc_seq == s) {
                    chunk |= @as(u16, 1) << @intCast(13 - i);
                }
            }

            std.mem.writeInt(u16, buf[status_offset..][0..2], chunk, .big);
            status_offset += 2;

            seq +%= @intCast(symbols_in_chunk);
            remaining -= symbols_in_chunk;
        }

        recv_delta_start = status_offset;

        // Receive deltas (small delta = 1 byte, 250us units)
        seq = self.base_seq;
        var last_time = self.reference_time_us;
        var delta_offset = recv_delta_start;

        for (0..packet_count) |_| {
            const idx = @as(usize, seq) % MAX_PACKETS;
            if (self.arrivals[idx].received and self.arrivals[idx].twcc_seq == seq) {
                const delta_us = self.arrivals[idx].arrival_time_us - last_time;
                const delta_250us: i16 = @intCast(@min(@max(@divTrunc(delta_us, 250), -128), 127));

                if (delta_offset < buf.len) {
                    buf[delta_offset] = @bitCast(@as(i8, @truncate(delta_250us)));
                    delta_offset += 1;
                }

                last_time = self.arrivals[idx].arrival_time_us;
            }
            seq +%= 1;
        }

        // Pad to 4-byte boundary
        while (delta_offset % 4 != 0 and delta_offset < buf.len) {
            buf[delta_offset] = 0;
            delta_offset += 1;
        }

        // Fill in RTCP length (in 32-bit words minus 1)
        const total_words = @as(u16, @intCast(delta_offset / 4 - 1));
        std.mem.writeInt(u16, buf[2..4], total_words, .big);

        // Advance base_seq for next feedback
        self.base_seq = self.max_seq +% 1;
        // Clear received flags
        for (&self.arrivals) |*a| {
            a.received = false;
        }

        return delta_offset;
    }

    fn countPendingPackets(self: *const TransportCcReceiver) usize {
        if (!self.initialized) return 0;

        const diff: i16 = @bitCast(self.max_seq -% self.base_seq);
        if (diff < 0) return 0;
        return @min(@as(usize, @intCast(diff)) + 1, MAX_PACKETS);
    }
};

/// Simple send-side bandwidth estimator based on Transport-CC feedback.
/// Uses delay-based estimation (simplified GCC).
pub const BandwidthEstimator = struct {
    estimated_bitrate_bps: u64, // current estimated bandwidth
    min_bitrate_bps: u64,
    max_bitrate_bps: u64,

    pub fn init() BandwidthEstimator {
        return .{
            .estimated_bitrate_bps = 300_000, // start at 300kbps
            .min_bitrate_bps = 30_000, // minimum 30kbps
            .max_bitrate_bps = 5_000_000, // maximum 5mbps
        };
    }

    /// Update estimate based on observed delay trend
    pub fn onDelayUpdate(self: *BandwidthEstimator, delay_gradient_ms: f64) void {
        if (delay_gradient_ms > 10.0) {
            // Increasing delay — reduce bitrate (multiplicative decrease)
            self.estimated_bitrate_bps = @max(
                self.min_bitrate_bps,
                self.estimated_bitrate_bps * 85 / 100,
            );
        } else if (delay_gradient_ms < -2.0) {
            // Decreasing delay — increase bitrate (additive increase)
            self.estimated_bitrate_bps = @min(
                self.max_bitrate_bps,
                self.estimated_bitrate_bps + 50_000,
            );
        }
        // Otherwise, stable — hold current estimate
    }

    pub fn getEstimatedBitrate(self: *const BandwidthEstimator) u64 {
        return self.estimated_bitrate_bps;
    }
};

// --- Tests ---

test "transport_cc_receiver_basic" {
    var recv = TransportCcReceiver.init();

    recv.onPacketReceived(1, 1000);
    recv.onPacketReceived(2, 2000);
    recv.onPacketReceived(3, 3000);

    var buf: [256]u8 = undefined;
    const len = recv.generateFeedback(0x11, 0x22, &buf);
    try std.testing.expect(len != null);
    try std.testing.expect(len.? > 16);
}

test "transport_cc_receiver_with_loss" {
    var recv = TransportCcReceiver.init();

    recv.onPacketReceived(1, 1000);
    // seq 2 missing
    recv.onPacketReceived(3, 3000);

    var buf: [256]u8 = undefined;
    const len = recv.generateFeedback(0x11, 0x22, &buf);
    try std.testing.expect(len != null);
}

test "bandwidth_estimator" {
    var bwe = BandwidthEstimator.init();
    try std.testing.expectEqual(@as(u64, 300_000), bwe.getEstimatedBitrate());

    // Congestion — should decrease
    bwe.onDelayUpdate(15.0);
    try std.testing.expect(bwe.getEstimatedBitrate() < 300_000);

    // Clear path — should increase
    const low = bwe.getEstimatedBitrate();
    bwe.onDelayUpdate(-5.0);
    try std.testing.expect(bwe.getEstimatedBitrate() > low);
}
