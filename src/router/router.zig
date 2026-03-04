const std = @import("std");
const rtp_packet = @import("../rtp/packet.zig");
const Producer = @import("../producer/producer.zig").Producer;
const SimpleConsumer = @import("../consumer/consumer.zig").SimpleConsumer;
const SimulcastConsumer = @import("../consumer/simulcast_consumer.zig").SimulcastConsumer;
const codecs = @import("../rtp/codecs.zig");

const log = std.log.scoped(.router);
const SimpleConsumerList = std.ArrayListUnmanaged(*SimpleConsumer);
const SimulcastConsumerList = std.ArrayListUnmanaged(*SimulcastConsumer);

/// Router is the core SFU routing component.
/// It maintains a mapping of SSRCs to Producers and routes RTP packets
/// from Producers to their subscribed Consumers.
pub const Router = struct {
    id: u32,
    allocator: std.mem.Allocator,
    // SSRC -> Producer lookup
    ssrc_to_producer: std.AutoHashMapUnmanaged(u32, *Producer),
    // Producer ID -> list of subscribed consumers
    producer_consumers: std.AutoHashMapUnmanaged(u32, *SimpleConsumerList),
    producer_consumer_index: std.ArrayListUnmanaged(?*SimpleConsumerList),
    // All producers by ID
    producers: std.AutoHashMapUnmanaged(u32, *Producer),
    // All consumers by ID
    consumers: std.AutoHashMapUnmanaged(u32, *SimpleConsumer),
    // Simulcast consumers
    simulcast_consumers: std.AutoHashMapUnmanaged(u32, *SimulcastConsumer),
    producer_simulcast_consumers: std.AutoHashMapUnmanaged(u32, *SimulcastConsumerList),
    producer_simulcast_index: std.ArrayListUnmanaged(?*SimulcastConsumerList),
    producer_has_simulcast_subs: std.ArrayListUnmanaged(bool),
    // ID counters
    next_producer_id: u32,
    next_consumer_id: u32,
    // Tiny hot cache for SSRC->Producer (cuts hash lookups on steady flows)
    ssrc_cache_keys: [2]u32,
    ssrc_cache_vals: [2]?*Producer,
    ssrc_cache_insert: u1,

    pub fn init(allocator: std.mem.Allocator, id: u32) Router {
        return .{
            .id = id,
            .allocator = allocator,
            .ssrc_to_producer = .empty,
            .producer_consumers = .empty,
            .producer_consumer_index = .empty,
            .producers = .empty,
            .consumers = .empty,
            .simulcast_consumers = .empty,
            .producer_simulcast_consumers = .empty,
            .producer_simulcast_index = .empty,
            .producer_has_simulcast_subs = .empty,
            .next_producer_id = 1,
            .next_consumer_id = 1,
            .ssrc_cache_keys = [_]u32{ 0, 0 },
            .ssrc_cache_vals = [_]?*Producer{ null, null },
            .ssrc_cache_insert = 0,
        };
    }

    pub fn deinit(self: *Router) void {
        // Clean up consumer lists
        var pc_iter = self.producer_consumers.iterator();
        while (pc_iter.next()) |entry| {
            const list = entry.value_ptr.*;
            list.deinit(self.allocator);
            self.allocator.destroy(list);
        }
        self.producer_consumers.deinit(self.allocator);
        self.producer_consumer_index.deinit(self.allocator);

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
            const list = entry.value_ptr.*;
            list.deinit(self.allocator);
            self.allocator.destroy(list);
        }
        self.producer_simulcast_consumers.deinit(self.allocator);
        self.producer_simulcast_index.deinit(self.allocator);
        self.producer_has_simulcast_subs.deinit(self.allocator);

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
        errdefer self.allocator.destroy(producer);

        const consumer_list = try self.allocator.create(SimpleConsumerList);
        errdefer self.allocator.destroy(consumer_list);
        consumer_list.* = .empty;

        try self.producers.put(self.allocator, id, producer);
        try self.ssrc_to_producer.put(self.allocator, ssrc, producer);
        try self.producer_consumers.put(self.allocator, id, consumer_list);
        try self.ensureProducerConsumerIndex(id);
        self.producer_consumer_index.items[id] = consumer_list;
        try self.ensureProducerSimulcastFlag(id);
        self.producer_has_simulcast_subs.items[id] = false;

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
        const consumer_list = self.getProducerConsumerList(producer_id) orelse return error.ProducerNotFound;
        try consumer_list.append(self.allocator, consumer);

        log.info("router {d}: created consumer {d} for producer {d} (ssrc={d})", .{
            self.id, id, producer_id, mapped_ssrc,
        });

        return consumer;
    }

    /// Route an RTP packet: find the Producer by SSRC, update stats, forward to Consumers.
    /// Returns true when a producer was found and processed, false otherwise.
    pub fn routeRtpPacket(self: *Router, pkt: *rtp_packet.Packet) bool {
        const producer = self.findProducerBySsrcCached(pkt.header.ssrc) orelse return false;

        // Determine simulcast layer if applicable
        const has_simulcast_subs = self.producerHasSimulcastSubs(producer.id);
        const spatial_layer: ?u8 = if (has_simulcast_subs and producer.simulcast)
            producer.getLayerBySsrc(pkt.header.ssrc)
        else
            null;

        // Let the producer process it (stats, optional NACK tracking)
        producer.receiveRtpPacket(pkt);

        // Forward to all consumers subscribed to this producer (indexed hot path).
        if (producer.id < self.producer_consumer_index.items.len) {
            if (self.producer_consumer_index.items[producer.id]) |consumer_list| {
                for (consumer_list.items) |consumer| {
                    consumer.sendRtpPacket(pkt);
                }
            }
        }

        // Also forward to simulcast consumers with layer info
        if (spatial_layer) |layer| {
            if (producer.id < self.producer_simulcast_index.items.len) {
                if (self.producer_simulcast_index.items[producer.id]) |sc_list| {
                    for (sc_list.items) |sc| {
                        sc.sendLayeredRtpPacket(pkt, layer);
                    }
                }
            }
        }

        return true;
    }

    fn findProducerBySsrcCached(self: *Router, ssrc: u32) ?*Producer {
        inline for (0..2) |i| {
            if (self.ssrc_cache_vals[i]) |p| {
                if (self.ssrc_cache_keys[i] == ssrc) return p;
            }
        }

        const producer = self.ssrc_to_producer.get(ssrc) orelse return null;
        const slot: usize = self.ssrc_cache_insert;
        self.ssrc_cache_keys[slot] = ssrc;
        self.ssrc_cache_vals[slot] = producer;
        self.ssrc_cache_insert +%= 1;
        return producer;
    }

    /// Remap a producer's SSRC: remove old mapping, update producer, add new mapping.
    /// Used when the browser's actual SSRC differs from the server-assigned one.
    pub fn remapProducerSsrc(self: *Router, producer_id: u32, new_ssrc: u32) !void {
        const producer = self.producers.get(producer_id) orelse return error.ProducerNotFound;
        const old_ssrc = producer.ssrc;

        // Remove old SSRC mapping
        _ = self.ssrc_to_producer.remove(old_ssrc);

        // Update producer's SSRC
        producer.ssrc = new_ssrc;

        // Add new mapping
        try self.ssrc_to_producer.put(self.allocator, new_ssrc, producer);

        // Invalidate old cache entry and refresh with new mapping
        inline for (0..2) |i| {
            if (self.ssrc_cache_vals[i] == producer or self.ssrc_cache_keys[i] == old_ssrc) {
                self.ssrc_cache_vals[i] = null;
            }
        }
        const slot: usize = self.ssrc_cache_insert;
        self.ssrc_cache_keys[slot] = new_ssrc;
        self.ssrc_cache_vals[slot] = producer;
        self.ssrc_cache_insert +%= 1;

        log.info("router {d}: remapped producer {d} ssrc to {d}", .{ self.id, producer_id, new_ssrc });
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

        // Add to producer's simulcast consumer list (direct index fast path)
        var list = self.getProducerSimulcastList(producer_id);
        if (list == null) {
            const created = try self.allocator.create(SimulcastConsumerList);
            created.* = .empty;
            try self.producer_simulcast_consumers.put(self.allocator, producer_id, created);
            try self.ensureProducerSimulcastIndex(producer_id);
            self.producer_simulcast_index.items[producer_id] = created;
            list = created;
        }
        try list.?.append(self.allocator, sc);
        try self.ensureProducerSimulcastFlag(producer_id);
        self.producer_has_simulcast_subs.items[producer_id] = true;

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
        inline for (0..2) |i| {
            if (self.ssrc_cache_vals[i] == producer or self.ssrc_cache_keys[i] == producer.ssrc) {
                self.ssrc_cache_vals[i] = null;
            }
        }

        // Remove consumer list
        if (self.producer_consumers.get(producer_id)) |list| {
            for (list.items) |consumer| {
                _ = self.consumers.remove(consumer.id);
                self.allocator.destroy(consumer);
            }
            list.deinit(self.allocator);
            self.allocator.destroy(list);
        }
        _ = self.producer_consumers.remove(producer_id);
        if (producer_id < self.producer_consumer_index.items.len) {
            self.producer_consumer_index.items[producer_id] = null;
        }

        // Remove simulcast consumer list and consumers
        if (self.producer_simulcast_consumers.get(producer_id)) |sc_list| {
            for (sc_list.items) |sc| {
                _ = self.simulcast_consumers.remove(sc.base.id);
                self.allocator.destroy(sc);
            }
            sc_list.deinit(self.allocator);
            self.allocator.destroy(sc_list);
        }
        _ = self.producer_simulcast_consumers.remove(producer_id);
        if (producer_id < self.producer_simulcast_index.items.len) {
            self.producer_simulcast_index.items[producer_id] = null;
        }
        if (producer_id < self.producer_has_simulcast_subs.items.len) {
            self.producer_has_simulcast_subs.items[producer_id] = false;
        }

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
        if (self.getProducerConsumerList(consumer.producer_id)) |list| {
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

    fn ensureProducerConsumerIndex(self: *Router, producer_id: u32) !void {
        if (producer_id < self.producer_consumer_index.items.len) return;
        const need = producer_id + 1 - self.producer_consumer_index.items.len;
        try self.producer_consumer_index.appendNTimes(self.allocator, null, need);
    }

    fn ensureProducerSimulcastIndex(self: *Router, producer_id: u32) !void {
        if (producer_id < self.producer_simulcast_index.items.len) return;
        const need = producer_id + 1 - self.producer_simulcast_index.items.len;
        try self.producer_simulcast_index.appendNTimes(self.allocator, null, need);
    }

    fn ensureProducerSimulcastFlag(self: *Router, producer_id: u32) !void {
        if (producer_id < self.producer_has_simulcast_subs.items.len) return;
        const need = producer_id + 1 - self.producer_has_simulcast_subs.items.len;
        try self.producer_has_simulcast_subs.appendNTimes(self.allocator, false, need);
    }

    fn producerHasSimulcastSubs(self: *const Router, producer_id: u32) bool {
        if (producer_id >= self.producer_has_simulcast_subs.items.len) return false;
        return self.producer_has_simulcast_subs.items[producer_id];
    }

    fn getProducerConsumerList(self: *Router, producer_id: u32) ?*SimpleConsumerList {
        if (producer_id < self.producer_consumer_index.items.len) {
            if (self.producer_consumer_index.items[producer_id]) |list| return list;
        }
        return self.producer_consumers.get(producer_id);
    }

    fn getProducerSimulcastList(self: *Router, producer_id: u32) ?*SimulcastConsumerList {
        if (producer_id < self.producer_simulcast_index.items.len) {
            if (self.producer_simulcast_index.items[producer_id]) |list| return list;
        }
        return self.producer_simulcast_consumers.get(producer_id);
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
    _ = router.routeRtpPacket(&pkt);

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
