const std = @import("std");
const rtp_packet = @import("../rtp/packet.zig");
const codecs = @import("../rtp/codecs.zig");
const SeqManager = @import("../rtp/seq_manager.zig").SeqManager;
const SimpleConsumer = @import("consumer.zig").SimpleConsumer;
const SendCallback = @import("consumer.zig").SendCallback;

const log = std.log.scoped(.simulcast_consumer);

/// SimulcastConsumer selects among multiple simulcast layers from a Producer.
/// It switches layers based on preferred spatial/temporal layers and available bandwidth.
/// Layer switching is gated on keyframes to avoid visual artifacts.
pub const SimulcastConsumer = struct {
    base: SimpleConsumer,
    // Layer selection
    current_spatial_layer: u8, // currently forwarded layer (0=low, 1=mid, 2=high)
    preferred_spatial_layer: u8, // desired layer
    target_spatial_layer: u8, // layer we're trying to switch to
    // Layer switch state
    switching: bool, // true while waiting for keyframe on target layer
    available_layers: [3]bool, // which layers have been seen

    pub fn init(
        id: u32,
        producer_id: u32,
        mapped_ssrc: u32,
        payload_type: u7,
    ) SimulcastConsumer {
        var base = SimpleConsumer.init(id, .video, producer_id, mapped_ssrc, payload_type);
        base.setStatsEnabled(true);
        return .{
            .base = base,
            .current_spatial_layer = 0,
            .preferred_spatial_layer = 2, // default: prefer highest quality
            .target_spatial_layer = 0,
            .switching = false,
            .available_layers = [_]bool{ false, false, false },
        };
    }

    /// Set the preferred spatial layer (0=low, 1=mid, 2=high)
    pub fn setPreferredLayers(self: *SimulcastConsumer, spatial: u8) void {
        if (spatial > 2) return;
        self.preferred_spatial_layer = spatial;

        if (spatial != self.current_spatial_layer) {
            self.target_spatial_layer = spatial;
            self.switching = true;
            log.info("consumer {d}: switching to spatial layer {d}", .{ self.base.id, spatial });
        }
    }

    /// Process an RTP packet from a specific simulcast layer
    /// spatial_layer: which layer this packet belongs to (0, 1, or 2)
    pub fn sendLayeredRtpPacket(
        self: *SimulcastConsumer,
        pkt: *const rtp_packet.Packet,
        spatial_layer: u8,
    ) void {
        if (self.base.paused) return;
        if (spatial_layer > 2) return;

        // Track which layers are active
        self.available_layers[spatial_layer] = true;

        // If we're switching layers, look for a keyframe on the target layer
        if (self.switching and spatial_layer == self.target_spatial_layer) {
            if (pkt.isKeyframe()) {
                // Got keyframe on target layer — switch!
                log.info("consumer {d}: layer switch {d} -> {d} (keyframe received)", .{
                    self.base.id,
                    self.current_spatial_layer,
                    self.target_spatial_layer,
                });

                // Sync sequence numbers for smooth transition
                self.base.syncToNewStream(pkt.header.sequence_number);
                self.current_spatial_layer = self.target_spatial_layer;
                self.switching = false;
                self.base.needs_keyframe = false;
            }
        }

        // Only forward packets from the current layer
        if (spatial_layer != self.current_spatial_layer) return;

        // Forward via the base consumer
        self.base.sendRtpPacket(pkt);
    }

    /// Get the current forwarding layer
    pub fn getCurrentLayer(self: *const SimulcastConsumer) u8 {
        return self.current_spatial_layer;
    }

    /// Get the preferred layer
    pub fn getPreferredLayer(self: *const SimulcastConsumer) u8 {
        return self.preferred_spatial_layer;
    }

    /// Check if a layer switch is in progress
    pub fn isSwitching(self: *const SimulcastConsumer) bool {
        return self.switching;
    }

    /// Set the send callback (delegates to base consumer)
    pub fn setSendCallback(self: *SimulcastConsumer, cb: SendCallback, ctx: *anyopaque) void {
        self.base.setSendCallback(cb, ctx);
    }
};

// --- Tests ---

test "simulcast_consumer_basic" {
    var sc = SimulcastConsumer.init(1, 10, 0xAAAA, 96);

    // Should start on layer 0 with preference for layer 2
    try std.testing.expectEqual(@as(u8, 0), sc.getCurrentLayer());
    try std.testing.expectEqual(@as(u8, 2), sc.getPreferredLayer());
}

test "simulcast_consumer_layer_switch" {
    const TestCtx = struct {
        fn send(_: []u8, _: *usize, _: *anyopaque) void {}
    };
    var dummy_ctx: u8 = 0;
    var sc = SimulcastConsumer.init(1, 10, 0xAAAA, 96);
    sc.setSendCallback(TestCtx.send, @ptrCast(&dummy_ctx));

    // Start forwarding on layer 0
    // Send a VP8 keyframe on layer 0 (bit 0 = 0 means keyframe)
    var kf_buf = [_]u8{
        0x80, 96,
        0x00, 0x01,
        0x00, 0x00, 0x00, 0xA0,
        0x11, 0x11, 0x11, 0x11,
        0x10, // VP8 keyframe (S=1, partition_id=0, P=0)
    };

    const kf_pkt = try rtp_packet.Packet.parse(&kf_buf);
    sc.sendLayeredRtpPacket(&kf_pkt, 0);
    // Should have forwarded (layer 0 is current)
    try std.testing.expectEqual(@as(u64, 1), sc.base.stats.packet_count);

    // Request switch to layer 2
    sc.setPreferredLayers(2);
    try std.testing.expect(sc.isSwitching());

    // Send non-keyframe on layer 2 — should NOT switch
    var non_kf_buf = [_]u8{
        0x80, 96,
        0x00, 0x02,
        0x00, 0x00, 0x00, 0xA0,
        0x33, 0x33, 0x33, 0x33,
        0x01, // VP8 non-keyframe
    };
    const non_kf_pkt = try rtp_packet.Packet.parse(&non_kf_buf);
    sc.sendLayeredRtpPacket(&non_kf_pkt, 2);
    try std.testing.expect(sc.isSwitching()); // still switching
    try std.testing.expectEqual(@as(u8, 0), sc.getCurrentLayer()); // still on layer 0

    // Send keyframe on layer 2 — should switch
    var kf2_buf = [_]u8{
        0x80, 96,
        0x00, 0x03,
        0x00, 0x00, 0x00, 0xA0,
        0x33, 0x33, 0x33, 0x33,
        0x10, // VP8 keyframe
    };
    const kf2_pkt = try rtp_packet.Packet.parse(&kf2_buf);
    sc.sendLayeredRtpPacket(&kf2_pkt, 2);
    try std.testing.expect(!sc.isSwitching()); // switched!
    try std.testing.expectEqual(@as(u8, 2), sc.getCurrentLayer()); // now on layer 2
}
