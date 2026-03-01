const std = @import("std");
const Router = @import("../router/router.zig").Router;
const codecs = @import("../rtp/codecs.zig");

const log = std.log.scoped(.room);

pub const Peer = struct {
    id: []const u8,
    producer_ids: std.ArrayListUnmanaged(u32),
    consumer_ids: std.ArrayListUnmanaged(u32),

    pub fn init(id: []const u8) Peer {
        return .{
            .id = id,
            .producer_ids = .empty,
            .consumer_ids = .empty,
        };
    }

    pub fn deinit(self: *Peer, allocator: std.mem.Allocator) void {
        self.producer_ids.deinit(allocator);
        self.consumer_ids.deinit(allocator);
    }
};

pub const Room = struct {
    id: []const u8,
    id_owned: []u8,
    router: Router,
    peers: std.StringHashMapUnmanaged(Peer),
    allocator: std.mem.Allocator,
    next_ssrc: u32,

    pub fn init(allocator: std.mem.Allocator, id: []const u8, router_id: u32) !Room {
        const id_copy = try allocator.alloc(u8, id.len);
        @memcpy(id_copy, id);

        return .{
            .id = id_copy,
            .id_owned = id_copy,
            .router = Router.init(allocator, router_id),
            .peers = .empty,
            .allocator = allocator,
            .next_ssrc = 1000,
        };
    }

    pub fn deinit(self: *Room) void {
        var iter = self.peers.iterator();
        while (iter.next()) |entry| {
            entry.value_ptr.deinit(self.allocator);
            self.allocator.free(entry.key_ptr.*);
        }
        self.peers.deinit(self.allocator);
        self.router.deinit();
        self.allocator.free(self.id_owned);
    }

    /// Add a peer to this room
    pub fn addPeer(self: *Room, peer_id: []const u8) !void {
        const id_copy = try self.allocator.alloc(u8, peer_id.len);
        @memcpy(id_copy, peer_id);

        try self.peers.put(self.allocator, id_copy, Peer.init(id_copy));
        log.info("room {s}: peer {s} joined", .{ self.id, peer_id });
    }

    /// Remove a peer from this room, cleaning up their producers and consumers
    pub fn removePeer(self: *Room, peer_id: []const u8) void {
        const entry = self.peers.getEntry(peer_id) orelse return;
        var peer = entry.value_ptr;

        // Remove all producers
        for (peer.producer_ids.items) |prod_id| {
            self.router.removeProducer(prod_id);
        }

        // Remove all consumers
        for (peer.consumer_ids.items) |cons_id| {
            self.router.removeConsumer(cons_id);
        }

        const key = entry.key_ptr.*;
        peer.deinit(self.allocator);
        self.peers.removeByPtr(entry.key_ptr);
        self.allocator.free(key);

        log.info("room {s}: peer {s} left", .{ self.id, peer_id });
    }

    /// Create a producer for a peer
    pub fn createProducer(
        self: *Room,
        peer_id: []const u8,
        kind: codecs.MediaKind,
        payload_type: u7,
        clock_rate: u32,
    ) !u32 {
        const peer = self.peers.getPtr(peer_id) orelse return error.PeerNotFound;

        const ssrc = self.next_ssrc;
        self.next_ssrc += 1;

        const producer = try self.router.createProducer(kind, ssrc, payload_type, clock_rate);
        try peer.producer_ids.append(self.allocator, producer.id);

        return producer.id;
    }

    /// Create a consumer for a peer (subscribing to a producer)
    pub fn createConsumer(
        self: *Room,
        peer_id: []const u8,
        producer_id: u32,
        kind: codecs.MediaKind,
        payload_type: u7,
    ) !u32 {
        const peer = self.peers.getPtr(peer_id) orelse return error.PeerNotFound;

        const mapped_ssrc = self.next_ssrc;
        self.next_ssrc += 1;

        const consumer = try self.router.createConsumer(producer_id, kind, mapped_ssrc, payload_type);
        try peer.consumer_ids.append(self.allocator, consumer.id);

        return consumer.id;
    }

    /// Get list of all producer IDs in the room (for a new peer to subscribe to)
    pub fn getAllProducerIds(self: *const Room, out: []u32) usize {
        var count: usize = 0;
        var iter = self.peers.iterator();
        while (iter.next()) |entry| {
            for (entry.value_ptr.producer_ids.items) |pid| {
                if (count >= out.len) return count;
                out[count] = pid;
                count += 1;
            }
        }
        return count;
    }

    pub fn peerCount(self: *const Room) usize {
        return self.peers.count();
    }
};

/// Manages all rooms
pub const RoomManager = struct {
    rooms: std.StringHashMapUnmanaged(*Room),
    allocator: std.mem.Allocator,
    next_router_id: u32,

    pub fn init(allocator: std.mem.Allocator) RoomManager {
        return .{
            .rooms = .empty,
            .allocator = allocator,
            .next_router_id = 1,
        };
    }

    pub fn deinit(self: *RoomManager) void {
        var iter = self.rooms.iterator();
        while (iter.next()) |entry| {
            entry.value_ptr.*.deinit();
            self.allocator.destroy(entry.value_ptr.*);
        }
        self.rooms.deinit(self.allocator);
    }

    pub fn createRoom(self: *RoomManager, room_id: []const u8) !*Room {
        if (self.rooms.contains(room_id)) return error.RoomAlreadyExists;

        const rid = self.next_router_id;
        self.next_router_id += 1;

        const room = try self.allocator.create(Room);
        errdefer self.allocator.destroy(room);
        room.* = try Room.init(self.allocator, room_id, rid);

        try self.rooms.put(self.allocator, room.id, room);

        log.info("created room {s}", .{room_id});
        return room;
    }

    pub fn getRoom(self: *RoomManager, room_id: []const u8) ?*Room {
        return self.rooms.get(room_id);
    }

    pub fn deleteRoom(self: *RoomManager, room_id: []const u8) void {
        const entry = self.rooms.getEntry(room_id) orelse return;
        const room = entry.value_ptr.*;
        self.rooms.removeByPtr(entry.key_ptr);
        room.deinit();
        self.allocator.destroy(room);
        log.info("deleted room {s}", .{room_id});
    }

    pub fn roomCount(self: *const RoomManager) usize {
        return self.rooms.count();
    }
};

// --- Tests ---

test "room_manager_create_delete" {
    const allocator = std.testing.allocator;
    var mgr = RoomManager.init(allocator);
    defer mgr.deinit();

    const room = try mgr.createRoom("test-room");
    try std.testing.expectEqualStrings("test-room", room.id);
    try std.testing.expectEqual(@as(usize, 1), mgr.roomCount());

    mgr.deleteRoom("test-room");
    try std.testing.expectEqual(@as(usize, 0), mgr.roomCount());
}

test "room_peer_management" {
    const allocator = std.testing.allocator;
    var mgr = RoomManager.init(allocator);
    defer mgr.deinit();

    const room = try mgr.createRoom("room1");
    try room.addPeer("peer-a");
    try room.addPeer("peer-b");
    try std.testing.expectEqual(@as(usize, 2), room.peerCount());

    room.removePeer("peer-a");
    try std.testing.expectEqual(@as(usize, 1), room.peerCount());
}

test "room_producer_consumer" {
    const allocator = std.testing.allocator;
    var mgr = RoomManager.init(allocator);
    defer mgr.deinit();

    const room = try mgr.createRoom("room1");
    try room.addPeer("alice");
    try room.addPeer("bob");

    // Alice produces audio
    const prod_id = try room.createProducer("alice", .audio, 111, 48000);
    try std.testing.expectEqual(@as(u32, 1), prod_id);

    // Bob consumes Alice's audio
    const cons_id = try room.createConsumer("bob", prod_id, .audio, 111);
    try std.testing.expectEqual(@as(u32, 1), cons_id);

    // Check producer IDs
    var prod_ids: [16]u32 = undefined;
    const count = room.getAllProducerIds(&prod_ids);
    try std.testing.expectEqual(@as(usize, 1), count);
    try std.testing.expectEqual(@as(u32, 1), prod_ids[0]);
}
