const std = @import("std");
const rtp_packet = @import("../rtp/packet.zig");
const Producer = @import("../producer/producer.zig").Producer;
const SimpleConsumer = @import("../consumer/consumer.zig").SimpleConsumer;
const SimulcastConsumer = @import("../consumer/simulcast_consumer.zig").SimulcastConsumer;
const codecs = @import("../rtp/codecs.zig");

const log = std.log.scoped(.router);

/// Router is the core SFU routing component.
/// It maintains a mapping of SSRCs to Producers and routes RTP packets
/// from Producers to their subscribed Consumers.
pub const Router = struct {
    id: u32,
    allocator: std.mem.Allocator,
    // SSRC -> Producer lookup
    ssrc_to_producer: std.AutoHashMapUnmanaged(u32, *Producer),
    // Producer ID -> list of subscribed consumers
    producer_consumers: std.AutoHashMapUnmanaged(u32, std.ArrayListUnmanaged(*SimpleConsumer)),
    // All producers by ID
    producers: std.AutoHashMapUnmanaged(u32, *Producer),
    // All consumers by ID
    consumers: std.AutoHashMapUnmanaged(u32, *SimpleConsumer),
    // Simulcast consumers
    simulcast_consumers: std.AutoHashMapUnmanaged(u32, *SimulcastConsumer),
    producer_simulcast_consumers: std.AutoHashMapUnmanaged(u32, std.ArrayListUnmanaged(*SimulcastConsumer)),
    // ID counters
    next_producer_id: u32,
    next_consumer_id: u32,

    pub fn init(allocator: std.mem.Allocator, id: u32) Router {
        return .{
            .id = id,
            .allocator = allocator,
            .ssrc_to_producer = .empty,
            .producer_consumers = .empty,
            .producers = .empty,
            .consumers = .empty,
            .simulcast_consumers = .empty,
            .producer_simulcast_consumers = .empty,
            .next_producer_id = 1,
            .next_consumer_id = 1,
        };
    }

    pub fn deinit(self: *Router) void {
        // Clean up consumer lists
        var pc_iter = self.producer_consumers.iterator();
        while (pc_iter.next()) |entry| {
            entry.value_ptr.deinit(self.allocator);
        }
        self.producer_consumers.deinit(self.allocator);

        // Clean up producers
        var prod_iter = self.producers.iterator();
        while (prod_iter.next()) |entry| {
            entry.value_ptr.*.deinit();
            self.allocator.destroy(entry.value_ptr.*);
        }
        self.producers.deinit(self.allocator);

        // Clean up simulcast consumer lists
        var psc_iter = self.producer_simulcast_consumers.iterator();
        while (psc_iter.next()) |entry| {
            entry.value_ptr.deinit(self.allocator);
        }
        self.producer_simulcast_consumers.deinit(self.allocator);

        // Clean up simulcast consumers
        var sc_iter = self.simulcast_consumers.iterator();
        while (sc_iter.next()) |entry| {
            self.allocator.destroy(entry.value_ptr.*);
        }
        self.simulcast_consumers.deinit(self.allocator);

        // Clean up consumers
        var cons_iter = self.consumers.iterator();
        while (cons_iter.next()) |entry| {
            self.allocator.destroy(entry.value_ptr.*);
        }
        self.consumers.deinit(self.allocator);

        self.ssrc_to_producer.deinit(self.allocator);
    }

    /// Create a new Producer and register it with this Router
    pub fn createProducer(
        self: *Router,
        kind: codecs.MediaKind,
        ssrc: u32,
        payload_type: u7,
        clock_rate: u32,
    ) !*Producer {
        const id = self.next_producer_id;
        self.next_producer_id += 1;

        const producer = try self.allocator.create(Producer);
        producer.* = Producer.init(self.allocator, id, kind, ssrc, payload_type, clock_rate);

        try self.producers.put(self.allocator, id, producer);
        try self.ssrc_to_producer.put(self.allocator, ssrc, producer);
        try self.producer_consumers.put(self.allocator, id, .empty);

        log.info("router {d}: created producer {d} (ssrc={d}, pt={d}, kind={s})", .{
            self.id,
            id,
            ssrc,
            payload_type,
            if (kind == .audio) @as([]const u8, "audio") else "video",
        });

        return producer;
    }

    /// Create a new Consumer that subscribes to a Producer
    pub fn createConsumer(
        self: *Router,
        producer_id: u32,
        kind: codecs.MediaKind,
        mapped_ssrc: u32,
        payload_type: u7,
    ) !*SimpleConsumer {
        // Verify producer exists
        if (!self.producers.contains(producer_id)) {
            return error.ProducerNotFound;
        }

        const id = self.next_consumer_id;
        self.next_consumer_id += 1;

        const consumer = try self.allocator.create(SimpleConsumer);
        consumer.* = SimpleConsumer.init(id, kind, producer_id, mapped_ssrc, payload_type);

        try self.consumers.put(self.allocator, id, consumer);

        // Add to producer's consumer list
        const consumer_list = self.producer_consumers.getPtr(producer_id) orelse return error.ProducerNotFound;
        try consumer_list.append(self.allocator, consumer);

        log.info("router {d}: created consumer {d} for producer {d} (ssrc={d})", .{
            self.id, id, producer_id, mapped_ssrc,
        });

        return consumer;
    }

    /// Route an RTP packet: find the Producer by SSRC, update stats, forward to Consumers
    pub fn routeRtpPacket(self: *Router, pkt: *rtp_packet.Packet) void {
        const producer = self.ssrc_to_producer.get(pkt.header.ssrc) orelse return;

        // Determine simulcast layer if applicable
        const spatial_layer: ?u8 = if (producer.simulcast)
            producer.getLayerBySsrc(pkt.header.ssrc)
        else
            null;

        // Let the producer process it (stats, NACK tracking)
        producer.receiveRtpPacket(pkt) catch |e| {
            log.warn("producer {d} receive error: {any}", .{ producer.id, e });
            return;
        };

        // Forward to all consumers subscribed to this producer
        const consumer_list = self.producer_consumers.get(producer.id) orelse return;
        for (consumer_list.items) |consumer| {
            consumer.sendRtpPacket(pkt);
        }

        // Also forward to simulcast consumers with layer info
        if (spatial_layer) |layer| {
            const sc_list = self.producer_simulcast_consumers.get(producer.id) orelse return;
            for (sc_list.items) |sc| {
                sc.sendLayeredRtpPacket(pkt, layer);
            }
        }
    }

    /// Register additional SSRCs for simulcast layers of a producer
    pub fn addSimulcastSsrc(self: *Router, producer_id: u32, ssrc: u32, rid: ?[]const u8, spatial_layer: u8) !void {
        const producer = self.producers.get(producer_id) orelse return error.ProducerNotFound;
        try self.ssrc_to_producer.put(self.allocator, ssrc, producer);
        producer.addSimulcastLayer(ssrc, rid, spatial_layer);
    }

    /// Create a SimulcastConsumer for a producer
    pub fn createSimulcastConsumer(
        self: *Router,
        producer_id: u32,
        mapped_ssrc: u32,
        payload_type: u7,
    ) !*SimulcastConsumer {
        if (!self.producers.contains(producer_id)) return error.ProducerNotFound;

        const id = self.next_consumer_id;
        self.next_consumer_id += 1;

        const sc = try self.allocator.create(SimulcastConsumer);
        sc.* = SimulcastConsumer.init(id, producer_id, mapped_ssrc, payload_type);

        try self.simulcast_consumers.put(self.allocator, id, sc);

        // Add to producer's simulcast consumer list
        const gop = try self.producer_simulcast_consumers.getOrPut(self.allocator, producer_id);
        if (!gop.found_existing) {
            gop.value_ptr.* = .empty;
        }
        try gop.value_ptr.append(self.allocator, sc);

        log.info("router {d}: created simulcast consumer {d} for producer {d}", .{ self.id, id, producer_id });
        return sc;
    }

    /// Get a Producer by SSRC
    pub fn getProducerBySsrc(self: *const Router, ssrc: u32) ?*Producer {
        return self.ssrc_to_producer.get(ssrc);
    }

    /// Get a Producer by ID
    pub fn getProducer(self: *const Router, id: u32) ?*Producer {
        return self.producers.get(id);
    }

    /// Get a Consumer by ID
    pub fn getConsumer(self: *const Router, id: u32) ?*SimpleConsumer {
        return self.consumers.get(id);
    }

    /// Remove a Producer and all its Consumers
    pub fn removeProducer(self: *Router, producer_id: u32) void {
        const producer = self.producers.get(producer_id) orelse return;

        // Remove SSRC mapping
        _ = self.ssrc_to_producer.remove(producer.ssrc);

        // Remove consumer list
        if (self.producer_consumers.getPtr(producer_id)) |list| {
            for (list.items) |consumer| {
                _ = self.consumers.remove(consumer.id);
                self.allocator.destroy(consumer);
            }
            list.deinit(self.allocator);
        }
        _ = self.producer_consumers.remove(producer_id);

        // Remove producer
        producer.deinit();
        self.allocator.destroy(producer);
        _ = self.producers.remove(producer_id);

        log.info("router {d}: removed producer {d}", .{ self.id, producer_id });
    }

    /// Remove a Consumer
    pub fn removeConsumer(self: *Router, consumer_id: u32) void {
        const consumer = self.consumers.get(consumer_id) orelse return;

        // Remove from producer's consumer list
        if (self.producer_consumers.getPtr(consumer.producer_id)) |list| {
            var i: usize = 0;
            while (i < list.items.len) {
                if (list.items[i].id == consumer_id) {
                    _ = list.swapRemove(i);
                    break;
                }
                i += 1;
            }
        }

        self.allocator.destroy(consumer);
        _ = self.consumers.remove(consumer_id);

        log.info("router {d}: removed consumer {d}", .{ self.id, consumer_id });
    }
};

// --- Tests ---

test "router_create_producer_consumer" {
    const allocator = std.testing.allocator;
    var router = Router.init(allocator, 1);
    defer router.deinit();

    // Create a producer
    const producer = try router.createProducer(.audio, 0x12345678, 111, 48000);
    try std.testing.expectEqual(@as(u32, 1), producer.id);
    try std.testing.expectEqual(@as(u32, 0x12345678), producer.ssrc);

    // Look up by SSRC
    const found = router.getProducerBySsrc(0x12345678);
    try std.testing.expect(found != null);
    try std.testing.expectEqual(@as(u32, 1), found.?.id);

    // Create a consumer
    const consumer = try router.createConsumer(producer.id, .audio, 0xAABBCCDD, 111);
    try std.testing.expectEqual(@as(u32, 1), consumer.id);
    try std.testing.expectEqual(@as(u32, 0xAABBCCDD), consumer.mapped_ssrc);
}

test "router_route_rtp_packet" {
    const allocator = std.testing.allocator;
    var router = Router.init(allocator, 1);
    defer router.deinit();

    const producer = try router.createProducer(.audio, 0x12345678, 111, 48000);
    _ = try router.createConsumer(producer.id, .audio, 0xAABBCCDD, 111);

    // Create an RTP packet with matching SSRC
    var buf = [_]u8{
        0x80, 111,
        0x00, 0x01,
        0x00, 0x00, 0x00, 0xA0,
        0x12, 0x34, 0x56, 0x78,
        0xDE, 0xAD,
    };

    var pkt = try rtp_packet.Packet.parse(&buf);
    router.routeRtpPacket(&pkt);

    // Verify producer received it
    try std.testing.expectEqual(@as(u64, 1), producer.stats.packet_count);
}

test "router_remove_producer" {
    const allocator = std.testing.allocator;
    var router = Router.init(allocator, 1);
    defer router.deinit();

    const producer = try router.createProducer(.video, 0xAAAA, 96, 90000);
    _ = try router.createConsumer(producer.id, .video, 0xBBBB, 96);
    _ = try router.createConsumer(producer.id, .video, 0xCCCC, 96);

    router.removeProducer(1);

    try std.testing.expect(router.getProducerBySsrc(0xAAAA) == null);
    try std.testing.expect(router.getProducer(1) == null);
    try std.testing.expect(router.getConsumer(1) == null);
    try std.testing.expect(router.getConsumer(2) == null);
}
