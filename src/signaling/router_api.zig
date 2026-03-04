const std = @import("std");
const http = @import("http_server.zig");
const static = @import("static_files.zig");
const RoomManager = @import("../room/room.zig").RoomManager;
const codecs = @import("../rtp/codecs.zig");
const sdp = @import("../sdp/sdp.zig");
const json = @import("../utils/json.zig");
const DtlsContext = @import("../dtls/dtls_transport.zig").DtlsContext;
const IceServer = @import("../ice/ice_server.zig").IceServer;
const peer_transport = @import("../transport/peer_transport.zig");
const PeerTransport = peer_transport.PeerTransport;
const ConsumerSendCtx = peer_transport.ConsumerSendCtx;

const log = std.log.scoped(.api);

// API-specific request types for fast JSON parsing
const CreateRoomRequest = struct { room_id: ?[]const u8 = null };
const JoinRoomRequest = struct { peer_id: ?[]const u8 = null, display_name: ?[]const u8 = null };
const UpdatePeerRequest = struct {
    display_name: ?[]const u8 = null,
    hand_raised: ?bool = null,
    mic_enabled: ?bool = null,
    cam_enabled: ?bool = null,
};
const ProduceRequest = struct { kind: ?[]const u8 = null };
const ConsumeRequest = struct { producer_id: ?u32 = null };

pub const ApiContext = struct {
    room_mgr: *RoomManager,
    allocator: std.mem.Allocator,
    ice_ufrag: []const u8,
    ice_pwd: []const u8,
    fingerprint: []const u8,
    server_ip: []const u8,
    media_port: u16,
    peer_transports: *std.AutoHashMapUnmanaged(u64, *PeerTransport),
    ssrc_room_cache: *std.AutoHashMapUnmanaged(u32, *@import("../room/room.zig").Room),
    ssrc_miss_cache: *std.AutoHashMapUnmanaged(u32, void),
    socket_handle: std.posix.socket_t,
};

/// Route an HTTP request to the appropriate handler
pub fn handleRequest(
    ctx: *ApiContext,
    req: *const http.Request,
    resp_buf: []u8,
) ![]const u8 {
    // CORS preflight
    if (req.method == .OPTIONS) {
        const resp = http.Response.text(204, "");
        return resp.serialize(resp_buf);
    }

    // Route based on path
    if (std.mem.eql(u8, req.path, "/rooms") and req.method == .POST) {
        return handleCreateRoom(ctx, req, resp_buf);
    }

    if (std.mem.eql(u8, req.path, "/rooms") and req.method == .GET) {
        return handleListRooms(ctx, resp_buf);
    }

    if (req.pathMatches("/rooms/*") and req.method == .GET and
        !req.pathMatches("/rooms/*/peers") and
        !req.pathMatches("/rooms/*/capabilities") and
        !req.pathMatches("/rooms/*/producers"))
    {
        return handleGetRoom(ctx, req, resp_buf);
    }

    if (req.pathMatches("/rooms/*/peers") and req.method == .POST) {
        return handleJoinRoom(ctx, req, resp_buf);
    }

    if (req.pathMatches("/rooms/*/peers") and req.method == .GET) {
        return handleListPeers(ctx, req, resp_buf);
    }

    if (req.pathMatches("/rooms/*/peers/*") and req.method == .DELETE) {
        return handleLeaveRoom(ctx, req, resp_buf);
    }

    if (req.pathMatches("/rooms/*/peers/*") and req.method == .PATCH) {
        return handleUpdatePeer(ctx, req, resp_buf);
    }

    if (req.pathMatches("/rooms/*/peers/*/produce") and req.method == .POST) {
        return handleProduce(ctx, req, resp_buf);
    }

    if (req.pathMatches("/rooms/*/peers/*/consume") and req.method == .POST) {
        return handleConsume(ctx, req, resp_buf);
    }

    if (req.pathMatches("/rooms/*/producers") and req.method == .GET) {
        return handleListProducers(ctx, req, resp_buf);
    }

    if (req.pathMatches("/rooms/*/capabilities") and req.method == .GET) {
        return handleGetCapabilities(ctx, resp_buf);
    }

    // SDP offer/answer endpoint
    if (req.pathMatches("/rooms/*/peers/*/sdp/offer") and req.method == .POST) {
        return handleSdpOffer(ctx, req, resp_buf);
    }

    // Static file serving — try exact file first, then SPA fallback
    if (req.method == .GET) {
        if (static.serveFile(req.path, resp_buf)) |response| {
            return response;
        }
        // SPA fallback only for extensionless routes.
        // Asset requests like /_app/chunk.js should remain 404 when missing.
        if (isSpaRoute(req.path)) {
            if (static.serveIndex(resp_buf)) |response| {
                return response;
            }
        }
    }

    const resp = http.Response.json(404, "{\"error\":\"not found\"}");
    return resp.serialize(resp_buf);
}

fn handleCreateRoom(ctx: *ApiContext, req: *const http.Request, resp_buf: []u8) ![]const u8 {
    const fast = json.parseFast(CreateRoomRequest, req.body) catch |e| switch (e) {
        error.FastPathUnsupported => {
            var json_body = json.Body.parse(ctx.allocator, req.body) catch {
                const resp = http.Response.json(400, "{\"error\":\"invalid json\"}");
                return resp.serialize(resp_buf);
            };
            defer json_body.deinit();
            const room_id = json_body.getString("roomId") orelse {
                const resp = http.Response.json(400, "{\"error\":\"missing roomId\"}");
                return resp.serialize(resp_buf);
            };
            return finishCreateRoom(ctx, room_id, resp_buf);
        },
        else => {
            const resp = http.Response.json(400, "{\"error\":\"invalid json\"}");
            return resp.serialize(resp_buf);
        },
    };

    const room_id = fast.room_id orelse {
        const resp = http.Response.json(400, "{\"error\":\"missing roomId\"}");
        return resp.serialize(resp_buf);
    };

    return finishCreateRoom(ctx, room_id, resp_buf);
}

fn finishCreateRoom(ctx: *ApiContext, room_id: []const u8, resp_buf: []u8) ![]const u8 {

    _ = ctx.room_mgr.createRoom(room_id) catch {
        const resp = http.Response.json(400, "{\"error\":\"room already exists\"}");
        return resp.serialize(resp_buf);
    };

    var body_buf: [256]u8 = undefined;
    var stream = std.io.fixedBufferStream(&body_buf);
    var w = json.streamingWriter(stream.writer());
    w.beginObject() catch unreachable;
    w.field("roomId", room_id) catch {
        const resp = http.Response.json(500, "{\"error\":\"internal error\"}");
        return resp.serialize(resp_buf);
    };
    w.endObject() catch unreachable;
    const body = stream.getWritten();

    const resp = http.Response.json(201, body);
    return resp.serialize(resp_buf);
}

fn handleListRooms(ctx: *ApiContext, resp_buf: []u8) ![]const u8 {
    var body_buf: [4096]u8 = undefined;
    var stream = std.io.fixedBufferStream(&body_buf);
    var w = json.streamingWriter(stream.writer());

    try w.beginObject();
    try w.fieldKey("rooms");
    try w.beginArray();
    var iter = ctx.room_mgr.rooms.iterator();
    while (iter.next()) |entry| {
        const room = entry.value_ptr.*;
        try w.beginObject();
        try w.field("id", room.id);
        try w.field("peers", room.peerCount());
        try w.endObject();
    }
    try w.endArray();
    try w.endObject();

    const resp = http.Response.json(200, stream.getWritten());
    return resp.serialize(resp_buf);
}

fn handleGetRoom(ctx: *ApiContext, req: *const http.Request, resp_buf: []u8) ![]const u8 {
    const room_id = getPathSegment(req.path, 1) orelse {
        const resp = http.Response.json(400, "{\"error\":\"invalid path\"}");
        return resp.serialize(resp_buf);
    };

    const room = ctx.room_mgr.getRoom(room_id) orelse {
        const resp = http.Response.json(404, "{\"error\":\"room not found\"}");
        return resp.serialize(resp_buf);
    };

    var body_buf: [4096]u8 = undefined;
    var stream = std.io.fixedBufferStream(&body_buf);
    var w = json.streamingWriter(stream.writer());

    try w.beginObject();
    try w.field("id", room.id);
    try w.field("peers", room.peerCount());
    try w.endObject();

    const resp = http.Response.json(200, stream.getWritten());
    return resp.serialize(resp_buf);
}

fn handleJoinRoom(ctx: *ApiContext, req: *const http.Request, resp_buf: []u8) ![]const u8 {
    const room_id = getPathSegment(req.path, 1) orelse {
        const resp = http.Response.json(400, "{\"error\":\"invalid path\"}");
        return resp.serialize(resp_buf);
    };

    var peer_id: ?[]const u8 = null;
    var display_name: ?[]const u8 = null;
    var join_use_fallback = false;
    const fast = json.parseFast(JoinRoomRequest, req.body) catch |e| switch (e) {
        error.FastPathUnsupported => blk: {
            join_use_fallback = true;
            break :blk JoinRoomRequest{};
        },
        else => {
            const resp = http.Response.json(400, "{\"error\":\"invalid json\"}");
            return resp.serialize(resp_buf);
        },
    };
    if (join_use_fallback) {
        var json_body = json.Body.parse(ctx.allocator, req.body) catch {
            const resp = http.Response.json(400, "{\"error\":\"invalid json\"}");
            return resp.serialize(resp_buf);
        };
        defer json_body.deinit();
        peer_id = json_body.getString("peerId");
        display_name = json_body.getString("displayName");
    } else {
        peer_id = fast.peer_id;
        display_name = fast.display_name;
    }

    const final_peer_id = peer_id orelse {
        const resp = http.Response.json(400, "{\"error\":\"missing peerId\"}");
        return resp.serialize(resp_buf);
    };

    const room = ctx.room_mgr.getRoom(room_id) orelse {
        const resp = http.Response.json(404, "{\"error\":\"room not found\"}");
        return resp.serialize(resp_buf);
    };

    room.addPeerWithName(final_peer_id, display_name) catch |e| {
        const resp = switch (e) {
            error.PeerAlreadyExists => http.Response.json(409, "{\"error\":\"peer already in room\"}"),
            else => http.Response.json(400, "{\"error\":\"failed to add peer\"}"),
        };
        return resp.serialize(resp_buf);
    };

    // Return existing producers so the new peer can subscribe
    var prod_ids: [64]u32 = undefined;
    const count = room.getAllProducerIds(&prod_ids);

    var body_buf: [4096]u8 = undefined;
    var stream = std.io.fixedBufferStream(&body_buf);
    var w = json.streamingWriter(stream.writer());

    try w.beginObject();
    try w.field("peerId", final_peer_id);
    try w.fieldKey("existingProducers");
    try w.beginArray();
    for (0..count) |i| {
        try w.element(prod_ids[i]);
    }
    try w.endArray();
    try w.endObject();

    const resp = http.Response.json(201, stream.getWritten());
    return resp.serialize(resp_buf);
}

fn handleListPeers(ctx: *ApiContext, req: *const http.Request, resp_buf: []u8) ![]const u8 {
    const room_id = getPathSegment(req.path, 1) orelse {
        const resp = http.Response.json(400, "{\"error\":\"invalid path\"}");
        return resp.serialize(resp_buf);
    };

    const room = ctx.room_mgr.getRoom(room_id) orelse {
        const resp = http.Response.json(404, "{\"error\":\"room not found\"}");
        return resp.serialize(resp_buf);
    };

    var body_buf: [8192]u8 = undefined;
    var stream = std.io.fixedBufferStream(&body_buf);
    var w = json.streamingWriter(stream.writer());

    try w.beginObject();
    try w.fieldKey("peers");
    try w.beginArray();
    var iter = room.peers.iterator();
    while (iter.next()) |entry| {
        const peer = entry.value_ptr;
        try w.beginObject();
        try w.field("id", peer.id);
        try w.field("displayName", peer.display_name);
        try w.field("producers", peer.producer_ids.items.len);
        try w.field("consumers", peer.consumer_ids.items.len);
        try w.field("handRaised", peer.hand_raised);
        try w.field("micEnabled", peer.mic_enabled);
        try w.field("camEnabled", peer.cam_enabled);
        try w.endObject();
    }
    try w.endArray();
    try w.endObject();

    const resp = http.Response.json(200, stream.getWritten());
    return resp.serialize(resp_buf);
}

fn handleLeaveRoom(ctx: *ApiContext, req: *const http.Request, resp_buf: []u8) ![]const u8 {
    const room_id = getPathSegment(req.path, 1) orelse {
        const resp = http.Response.json(400, "{\"error\":\"invalid path\"}");
        return resp.serialize(resp_buf);
    };

    const peer_id = getPathSegment(req.path, 3) orelse {
        const resp = http.Response.json(400, "{\"error\":\"invalid path\"}");
        return resp.serialize(resp_buf);
    };

    const room = ctx.room_mgr.getRoom(room_id) orelse {
        const resp = http.Response.json(404, "{\"error\":\"room not found\"}");
        return resp.serialize(resp_buf);
    };

    // Remove cache entries for this peer's producers before room teardown.
    var ssrcs: [64]u32 = undefined;
    var ssrc_count: usize = 0;
    if (room.peers.getPtr(peer_id)) |peer| {
        for (peer.producer_ids.items) |prod_id| {
            if (room.router.getProducer(prod_id)) |producer| {
                if (ssrc_count < ssrcs.len) {
                    ssrcs[ssrc_count] = producer.ssrc;
                    ssrc_count += 1;
                }
            }
        }
    }

    room.removePeer(peer_id);
    for (0..ssrc_count) |i| {
        _ = ctx.ssrc_room_cache.remove(ssrcs[i]);
        _ = ctx.ssrc_miss_cache.remove(ssrcs[i]);
    }
    cleanupPeerTransportsForPeer(ctx, peer_id);

    const resp = http.Response.json(200, "{\"ok\":true}");
    return resp.serialize(resp_buf);
}

fn handleUpdatePeer(ctx: *ApiContext, req: *const http.Request, resp_buf: []u8) ![]const u8 {
    const room_id = getPathSegment(req.path, 1) orelse {
        const resp = http.Response.json(400, "{\"error\":\"invalid path\"}");
        return resp.serialize(resp_buf);
    };
    const peer_id = getPathSegment(req.path, 3) orelse {
        const resp = http.Response.json(400, "{\"error\":\"invalid path\"}");
        return resp.serialize(resp_buf);
    };

    const room = ctx.room_mgr.getRoom(room_id) orelse {
        const resp = http.Response.json(404, "{\"error\":\"room not found\"}");
        return resp.serialize(resp_buf);
    };

    var display_name: ?[]const u8 = null;
    var hand_raised: ?bool = null;
    var mic_enabled: ?bool = null;
    var cam_enabled: ?bool = null;

    var update_use_fallback = false;
    const fast = json.parseFast(UpdatePeerRequest, req.body) catch |e| switch (e) {
        error.FastPathUnsupported => blk: {
            update_use_fallback = true;
            break :blk UpdatePeerRequest{};
        },
        else => {
            const resp = http.Response.json(400, "{\"error\":\"invalid json\"}");
            return resp.serialize(resp_buf);
        },
    };

    if (update_use_fallback) {
        var json_body = json.Body.parse(ctx.allocator, req.body) catch {
            const resp = http.Response.json(400, "{\"error\":\"invalid json\"}");
            return resp.serialize(resp_buf);
        };
        defer json_body.deinit();
        display_name = json_body.getString("displayName");
        hand_raised = json_body.getBool("handRaised");
        mic_enabled = json_body.getBool("micEnabled");
        cam_enabled = json_body.getBool("camEnabled");
    } else {
        display_name = fast.display_name;
        hand_raised = fast.hand_raised;
        mic_enabled = fast.mic_enabled;
        cam_enabled = fast.cam_enabled;
    }

    room.updatePeerState(peer_id, display_name, hand_raised, mic_enabled, cam_enabled) catch {
        const resp = http.Response.json(404, "{\"error\":\"peer not found\"}");
        return resp.serialize(resp_buf);
    };

    const resp = http.Response.json(200, "{\"ok\":true}");
    return resp.serialize(resp_buf);
}

fn handleProduce(ctx: *ApiContext, req: *const http.Request, resp_buf: []u8) ![]const u8 {
    const room_id = getPathSegment(req.path, 1) orelse {
        const resp = http.Response.json(400, "{\"error\":\"invalid path\"}");
        return resp.serialize(resp_buf);
    };

    const peer_id = getPathSegment(req.path, 3) orelse {
        const resp = http.Response.json(400, "{\"error\":\"invalid path\"}");
        return resp.serialize(resp_buf);
    };

    var kind_str: []const u8 = "audio";
    var produce_use_fallback = false;
    const fast = json.parseFast(ProduceRequest, req.body) catch |e| switch (e) {
        error.FastPathUnsupported => blk: {
            produce_use_fallback = true;
            break :blk ProduceRequest{};
        },
        else => {
            const resp = http.Response.json(400, "{\"error\":\"invalid json\"}");
            return resp.serialize(resp_buf);
        },
    };
    if (produce_use_fallback) {
        var json_body = json.Body.parse(ctx.allocator, req.body) catch {
            const resp = http.Response.json(400, "{\"error\":\"invalid json\"}");
            return resp.serialize(resp_buf);
        };
        defer json_body.deinit();
        kind_str = json_body.getString("kind") orelse "audio";
    } else if (fast.kind) |s| {
        kind_str = s;
    }

    const kind: codecs.MediaKind = if (std.mem.eql(u8, kind_str, "video")) .video else .audio;

    const room = ctx.room_mgr.getRoom(room_id) orelse {
        const resp = http.Response.json(404, "{\"error\":\"room not found\"}");
        return resp.serialize(resp_buf);
    };

    // Use default codec params based on kind
    const pt: u7 = if (kind == .audio) 111 else 96;
    const clock: u32 = if (kind == .audio) 48000 else 90000;

    const prod_id = room.createProducer(peer_id, kind, pt, clock) catch {
        const resp = http.Response.json(400, "{\"error\":\"failed to create producer\"}");
        return resp.serialize(resp_buf);
    };
    if (room.router.getProducer(prod_id)) |producer| {
        ctx.ssrc_room_cache.put(ctx.allocator, producer.ssrc, room) catch {};
        _ = ctx.ssrc_miss_cache.remove(producer.ssrc);
    }

    var body_buf: [256]u8 = undefined;
    var stream = std.io.fixedBufferStream(&body_buf);
    var w = json.streamingWriter(stream.writer());
    try w.beginObject();
    try w.field("producerId", prod_id);
    try w.endObject();
    const body = stream.getWritten();

    const resp = http.Response.json(201, body);
    return resp.serialize(resp_buf);
}

fn handleConsume(ctx: *ApiContext, req: *const http.Request, resp_buf: []u8) ![]const u8 {
    const room_id = getPathSegment(req.path, 1) orelse {
        const resp = http.Response.json(400, "{\"error\":\"invalid path\"}");
        return resp.serialize(resp_buf);
    };

    const peer_id = getPathSegment(req.path, 3) orelse {
        const resp = http.Response.json(400, "{\"error\":\"invalid path\"}");
        return resp.serialize(resp_buf);
    };

    var prod_id: ?u32 = null;
    var consume_use_fallback = false;
    const fast = json.parseFast(ConsumeRequest, req.body) catch |e| switch (e) {
        error.FastPathUnsupported => blk: {
            consume_use_fallback = true;
            break :blk ConsumeRequest{};
        },
        else => {
            const resp = http.Response.json(400, "{\"error\":\"invalid json\"}");
            return resp.serialize(resp_buf);
        },
    };
    if (consume_use_fallback) {
        var json_body = json.Body.parse(ctx.allocator, req.body) catch {
            const resp = http.Response.json(400, "{\"error\":\"invalid json\"}");
            return resp.serialize(resp_buf);
        };
        defer json_body.deinit();
        prod_id = json_body.getNumberU32("producerId");
    } else {
        prod_id = fast.producer_id;
    }

    const final_prod_id = prod_id orelse {
        const resp = http.Response.json(400, "{\"error\":\"missing producerId\"}");
        return resp.serialize(resp_buf);
    };

    const room = ctx.room_mgr.getRoom(room_id) orelse {
        const resp = http.Response.json(404, "{\"error\":\"room not found\"}");
        return resp.serialize(resp_buf);
    };

    const producer = room.router.getProducer(final_prod_id) orelse {
        const resp = http.Response.json(404, "{\"error\":\"producer not found\"}");
        return resp.serialize(resp_buf);
    };

    const cons_id = room.createConsumer(peer_id, final_prod_id, producer.kind, producer.payload_type) catch {
        const resp = http.Response.json(400, "{\"error\":\"failed to create consumer\"}");
        return resp.serialize(resp_buf);
    };

    const source_peer_id = room.producer_owner.get(final_prod_id) orelse "";
    var source_display_name: []const u8 = source_peer_id;
    if (source_peer_id.len > 0) {
        if (room.peers.getPtr(source_peer_id)) |owner_peer| {
            source_display_name = owner_peer.display_name;
        }
    }

    // Wire consumer callback if the consuming peer already has a bound transport
    wireConsumerIfTransportBound(ctx, room, peer_id, cons_id);

    var body_buf: [512]u8 = undefined;
    var stream = std.io.fixedBufferStream(&body_buf);
    var w = json.streamingWriter(stream.writer());
    try w.beginObject();
    try w.field("consumerId", cons_id);
    try w.field("producerId", final_prod_id);
    try w.field("kind", if (producer.kind == .audio) @as([]const u8, "audio") else "video");
    try w.field("sourcePeerId", source_peer_id);
    try w.field("sourceDisplayName", source_display_name);
    try w.endObject();
    const body = stream.getWritten();

    const resp = http.Response.json(201, body);
    return resp.serialize(resp_buf);
}

fn handleGetCapabilities(ctx: *ApiContext, resp_buf: []u8) ![]const u8 {
    _ = ctx;
    var body_buf: [2048]u8 = undefined;
    var stream = std.io.fixedBufferStream(&body_buf);
    var w = json.streamingWriter(stream.writer());

    try w.beginObject();
    try w.fieldKey("codecs");
    try w.beginArray();
    for (codecs.supported_codecs) |codec| {
        try w.beginObject();
        try w.field("name", codec.name);
        try w.field("pt", codec.payload_type);
        try w.field("clockRate", codec.clock_rate);
        try w.field("kind", if (codec.kind == .audio) @as([]const u8, "audio") else "video");
        try w.endObject();
    }
    try w.endArray();
    try w.endObject();

    const resp = http.Response.json(200, stream.getWritten());
    return resp.serialize(resp_buf);
}

fn handleListProducers(ctx: *ApiContext, req: *const http.Request, resp_buf: []u8) ![]const u8 {
    const room_id = getPathSegment(req.path, 1) orelse {
        const resp = http.Response.json(400, "{\"error\":\"invalid path\"}");
        return resp.serialize(resp_buf);
    };

    const room = ctx.room_mgr.getRoom(room_id) orelse {
        const resp = http.Response.json(404, "{\"error\":\"room not found\"}");
        return resp.serialize(resp_buf);
    };

    var prod_ids: [64]u32 = undefined;
    const count = room.getAllProducerIds(&prod_ids);

    var body_buf: [4096]u8 = undefined;
    var stream = std.io.fixedBufferStream(&body_buf);
    var w = json.streamingWriter(stream.writer());

    try w.beginObject();
    try w.fieldKey("producers");
    try w.beginArray();
    for (0..count) |i| {
        try w.element(prod_ids[i]);
    }
    try w.endArray();
    try w.fieldKey("details");
    try w.beginArray();
    for (0..count) |i| {
        const prod_id = prod_ids[i];
        const producer = room.router.getProducer(prod_id) orelse continue;
        const owner_peer_id = room.producer_owner.get(prod_id) orelse "";
        var owner_name: []const u8 = owner_peer_id;
        if (owner_peer_id.len > 0) {
            if (room.peers.getPtr(owner_peer_id)) |owner_peer| {
                owner_name = owner_peer.display_name;
            }
        }
        try w.beginObject();
        try w.field("id", prod_id);
        try w.field("kind", if (producer.kind == .audio) @as([]const u8, "audio") else "video");
        try w.field("peerId", owner_peer_id);
        try w.field("displayName", owner_name);
        try w.endObject();
    }
    try w.endArray();
    try w.endObject();

    const resp = http.Response.json(200, stream.getWritten());
    return resp.serialize(resp_buf);
}

fn handleSdpOffer(ctx: *ApiContext, req: *const http.Request, resp_buf: []u8) ![]const u8 {
    var json_body = json.Body.parse(ctx.allocator, req.body) catch {
        const resp = http.Response.json(400, "{\"error\":\"invalid json\"}");
        return resp.serialize(resp_buf);
    };
    defer json_body.deinit();

    const sdp_text = json_body.getString("sdp") orelse {
        const resp = http.Response.json(400, "{\"error\":\"missing sdp\"}");
        return resp.serialize(resp_buf);
    };

    // Extract peer_id from URL: /rooms/*/peers/*/sdp/offer
    const peer_id = getPathSegment(req.path, 3) orelse {
        const resp = http.Response.json(400, "{\"error\":\"invalid path\"}");
        return resp.serialize(resp_buf);
    };

    const room_id = getPathSegment(req.path, 1) orelse {
        const resp = http.Response.json(400, "{\"error\":\"invalid path\"}");
        return resp.serialize(resp_buf);
    };

    var offer = sdp.parse(ctx.allocator, sdp_text) catch {
        const resp = http.Response.json(400, "{\"error\":\"invalid SDP\"}");
        return resp.serialize(resp_buf);
    };
    defer offer.deinit();

    // Extract browser SSRCs from offer and remap producers
    const room = ctx.room_mgr.getRoom(room_id);
    if (room) |r| {
        const peer = r.peers.getPtr(peer_id);
        if (peer) |p| {
            var audio_idx: usize = 0;
            var video_idx: usize = 0;
            for (offer.media_sections.items) |*ms| {
                if (ms.ssrcs.items.len == 0) continue;
                const browser_ssrc = ms.ssrcs.items[0].ssrc;

                // Match to producer by kind order
                for (p.producer_ids.items) |prod_id| {
                    const producer = r.router.getProducer(prod_id) orelse continue;
                    if (ms.media_type == .audio and producer.kind == .audio) {
                        if (audio_idx == 0) {
                            const old_ssrc = producer.ssrc;
                            r.remapProducerSsrc(prod_id, browser_ssrc) catch |e| {
                                log.warn("failed to remap audio producer {d}: {any}", .{ prod_id, e });
                            };
                            _ = ctx.ssrc_room_cache.remove(old_ssrc);
                            _ = ctx.ssrc_miss_cache.remove(old_ssrc);
                            ctx.ssrc_room_cache.put(ctx.allocator, browser_ssrc, r) catch {};
                            _ = ctx.ssrc_miss_cache.remove(browser_ssrc);
                            log.info("remapped audio producer {d} to browser ssrc {d}", .{ prod_id, browser_ssrc });
                            audio_idx += 1;
                            break;
                        }
                    } else if (ms.media_type == .video and producer.kind == .video) {
                        if (video_idx == 0) {
                            const old_ssrc = producer.ssrc;
                            r.remapProducerSsrc(prod_id, browser_ssrc) catch |e| {
                                log.warn("failed to remap video producer {d}: {any}", .{ prod_id, e });
                            };
                            _ = ctx.ssrc_room_cache.remove(old_ssrc);
                            _ = ctx.ssrc_miss_cache.remove(old_ssrc);
                            ctx.ssrc_room_cache.put(ctx.allocator, browser_ssrc, r) catch {};
                            _ = ctx.ssrc_miss_cache.remove(browser_ssrc);
                            log.info("remapped video producer {d} to browser ssrc {d}", .{ prod_id, browser_ssrc });
                            video_idx += 1;
                            break;
                        }
                    }
                }
            }
        }
    }

    // Generate SDP answer
    var answer_buf: [8192]u8 = undefined;
    const answer = sdp.generateAnswer(
        &answer_buf,
        ctx.ice_ufrag,
        ctx.ice_pwd,
        ctx.fingerprint,
        ctx.server_ip,
        ctx.media_port,
        &offer,
    ) catch {
        const resp = http.Response.json(500, "{\"error\":\"failed to generate SDP answer\"}");
        return resp.serialize(resp_buf);
    };

    // Wrap in JSON response — StreamingWriter handles SDP string escaping automatically
    var body_buf: [16384]u8 = undefined;
    var stream = std.io.fixedBufferStream(&body_buf);
    var w = json.streamingWriter(stream.writer());

    try w.beginObject();
    try w.field("type", @as([]const u8, "answer"));
    try w.field("sdp", answer);
    try w.endObject();

    const resp = http.Response.json(200, stream.getWritten());
    return resp.serialize(resp_buf);
}

/// Get a path segment by index (0-based, splitting on '/')
fn getPathSegment(path: []const u8, index: usize) ?[]const u8 {
    var parts = std.mem.splitScalar(u8, path, '/');
    var i: usize = 0;
    while (parts.next()) |part| {
        if (part.len == 0) continue;
        if (i == index) return part;
        i += 1;
    }
    return null;
}

fn isSpaRoute(path: []const u8) bool {
    if (std.mem.eql(u8, path, "/")) return true;

    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return true;
    const last_segment = if (slash + 1 < path.len) path[slash + 1 ..] else "";
    if (last_segment.len == 0) return true;

    return std.mem.indexOfScalar(u8, last_segment, '.') == null;
}

/// Wire a single consumer's send callback if the consuming peer has an already-bound transport
fn wireConsumerIfTransportBound(
    ctx: *ApiContext,
    room: *@import("../room/room.zig").Room,
    consuming_peer_id: []const u8,
    consumer_id: u32,
) void {
    // Find the PeerTransport bound to this peer
    var pt_iter = ctx.peer_transports.iterator();
    while (pt_iter.next()) |entry| {
        const pt = entry.value_ptr.*;
        const bound_id = pt.peer_id orelse continue;
        if (!std.mem.eql(u8, bound_id, consuming_peer_id)) continue;

        // Found the transport — ensure ConsumerSendCtx exists
        if (!pt.send_ctx_initialized) {
            pt.send_ctx = .{
                .pt = pt,
                .socket_handle = ctx.socket_handle,
            };
            pt.send_ctx_initialized = true;
        }

        const consumer = room.router.getConsumer(consumer_id) orelse return;
        consumer.setSendCallback(
            peer_transport.consumerSendCallback,
            @ptrCast(&pt.send_ctx),
        );
        log.info("wired consumer {d} callback for peer {s} at consume-time", .{ consumer_id, consuming_peer_id });
        return;
    }
}

/// Remove and destroy any transports bound to a leaving peer.
/// Handles duplicate addr-key mappings that may point at the same transport.
fn cleanupPeerTransportsForPeer(ctx: *ApiContext, peer_id: []const u8) void {
    while (true) {
        var key_to_remove: ?u64 = null;
        var pt_to_check: ?*PeerTransport = null;

        var iter = ctx.peer_transports.iterator();
        while (iter.next()) |entry| {
            const pt = entry.value_ptr.*;
            const bound = pt.peer_id orelse continue;
            if (!std.mem.eql(u8, bound, peer_id)) continue;
            key_to_remove = entry.key_ptr.*;
            pt_to_check = pt;
            break;
        }

        const key = key_to_remove orelse break;
        const pt = pt_to_check.?;
        _ = ctx.peer_transports.remove(key);

        var still_mapped = false;
        var check_iter = ctx.peer_transports.iterator();
        while (check_iter.next()) |entry| {
            if (entry.value_ptr.* == pt) {
                still_mapped = true;
                break;
            }
        }
        if (!still_mapped) {
            pt.deinit(ctx.allocator);
            ctx.allocator.destroy(pt);
        }
    }
}

// --- Tests ---

test "extract_json_string" {
    const json_input = "{\"roomId\":\"test-123\",\"name\":\"hi\"}";
    var body = try json.Body.parse(std.testing.allocator, json_input);
    defer body.deinit();
    try std.testing.expectEqualStrings("test-123", body.getString("roomId").?);
    try std.testing.expectEqualStrings("hi", body.getString("name").?);
    try std.testing.expect(body.getString("missing") == null);
}

test "get_path_segment" {
    try std.testing.expectEqualStrings("rooms", getPathSegment("/rooms/abc/peers", 0).?);
    try std.testing.expectEqualStrings("abc", getPathSegment("/rooms/abc/peers", 1).?);
    try std.testing.expectEqualStrings("peers", getPathSegment("/rooms/abc/peers", 2).?);
    try std.testing.expect(getPathSegment("/rooms/abc/peers", 5) == null);
}

test "is_spa_route" {
    try std.testing.expect(isSpaRoute("/"));
    try std.testing.expect(isSpaRoute("/room/abc123"));
    try std.testing.expect(!isSpaRoute("/_app/immutable/chunks/foo.js"));
    try std.testing.expect(!isSpaRoute("/assets/app.css"));
}

test "handle_create_room" {
    const allocator = std.testing.allocator;
    var room_mgr = RoomManager.init(allocator);
    defer room_mgr.deinit();

    var pt_map: std.AutoHashMapUnmanaged(u64, *PeerTransport) = .empty;
    defer pt_map.deinit(allocator);
    var ssrc_room_cache: std.AutoHashMapUnmanaged(u32, *@import("../room/room.zig").Room) = .empty;
    defer ssrc_room_cache.deinit(allocator);
    var ssrc_miss_cache: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer ssrc_miss_cache.deinit(allocator);

    var ctx = ApiContext{
        .room_mgr = &room_mgr,
        .allocator = allocator,
        .ice_ufrag = "test",
        .ice_pwd = "testpwd",
        .fingerprint = "sha-256 AA:BB",
        .server_ip = "127.0.0.1",
        .media_port = 4000,
        .peer_transports = &pt_map,
        .ssrc_room_cache = &ssrc_room_cache,
        .ssrc_miss_cache = &ssrc_miss_cache,
        .socket_handle = 0,
    };

    const raw = "POST /rooms HTTP/1.1\r\nContent-Length: 22\r\n\r\n{\"roomId\":\"my-room-1\"}";
    const parsed = http.parseRequest(raw).?;

    var resp_buf: [4096]u8 = undefined;
    const resp = try handleRequest(&ctx, &parsed.request, &resp_buf);

    try std.testing.expect(std.mem.indexOf(u8, resp, "201 Created") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp, "my-room-1") != null);
    try std.testing.expectEqual(@as(usize, 1), room_mgr.roomCount());
}

test "handle_join_room_duplicate_peer_returns_conflict" {
    const allocator = std.testing.allocator;
    var room_mgr = RoomManager.init(allocator);
    defer room_mgr.deinit();

    _ = try room_mgr.createRoom("r1");

    var pt_map: std.AutoHashMapUnmanaged(u64, *PeerTransport) = .empty;
    defer pt_map.deinit(allocator);
    var ssrc_room_cache: std.AutoHashMapUnmanaged(u32, *@import("../room/room.zig").Room) = .empty;
    defer ssrc_room_cache.deinit(allocator);
    var ssrc_miss_cache: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer ssrc_miss_cache.deinit(allocator);

    var ctx = ApiContext{
        .room_mgr = &room_mgr,
        .allocator = allocator,
        .ice_ufrag = "u",
        .ice_pwd = "p",
        .fingerprint = "f",
        .server_ip = "127.0.0.1",
        .media_port = 4000,
        .peer_transports = &pt_map,
        .ssrc_room_cache = &ssrc_room_cache,
        .ssrc_miss_cache = &ssrc_miss_cache,
        .socket_handle = 0,
    };

    const req1_raw = "POST /rooms/r1/peers HTTP/1.1\r\nContent-Length: 18\r\n\r\n{\"peerId\":\"alice\"}";
    const req2_raw = "POST /rooms/r1/peers HTTP/1.1\r\nContent-Length: 18\r\n\r\n{\"peerId\":\"alice\"}";

    const req1 = http.parseRequest(req1_raw).?;
    const req2 = http.parseRequest(req2_raw).?;

    var resp_buf: [4096]u8 = undefined;
    const first = try handleRequest(&ctx, &req1.request, &resp_buf);
    try std.testing.expect(std.mem.indexOf(u8, first, "201 Created") != null);

    const second = try handleRequest(&ctx, &req2.request, &resp_buf);
    try std.testing.expect(std.mem.indexOf(u8, second, "409 Conflict") != null);
}

test "cleanup_peer_transports_for_peer_removes_all_mappings" {
    const allocator = std.testing.allocator;

    var room_mgr = RoomManager.init(allocator);
    defer room_mgr.deinit();

    var pt_map: std.AutoHashMapUnmanaged(u64, *PeerTransport) = .empty;
    defer pt_map.deinit(allocator);
    var ssrc_room_cache: std.AutoHashMapUnmanaged(u32, *@import("../room/room.zig").Room) = .empty;
    defer ssrc_room_cache.deinit(allocator);
    var ssrc_miss_cache: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer ssrc_miss_cache.deinit(allocator);

    const pt1 = try allocator.create(PeerTransport);
    pt1.* = PeerTransport.init(undefined, 0);
    pt1.peer_id = "alice";
    try pt_map.put(allocator, 1, pt1);
    try pt_map.put(allocator, 2, pt1); // duplicate key mapping for same transport

    const pt2 = try allocator.create(PeerTransport);
    pt2.* = PeerTransport.init(undefined, 0);
    pt2.peer_id = "bob";
    try pt_map.put(allocator, 3, pt2);

    var ctx = ApiContext{
        .room_mgr = &room_mgr,
        .allocator = allocator,
        .ice_ufrag = "u",
        .ice_pwd = "p",
        .fingerprint = "f",
        .server_ip = "127.0.0.1",
        .media_port = 4000,
        .peer_transports = &pt_map,
        .ssrc_room_cache = &ssrc_room_cache,
        .ssrc_miss_cache = &ssrc_miss_cache,
        .socket_handle = 0,
    };

    cleanupPeerTransportsForPeer(&ctx, "alice");

    try std.testing.expectEqual(@as(usize, 1), pt_map.count());
    try std.testing.expect(pt_map.get(1) == null);
    try std.testing.expect(pt_map.get(2) == null);
    try std.testing.expect(pt_map.get(3) == pt2);

    pt2.deinit(allocator);
    allocator.destroy(pt2);
    _ = pt_map.remove(3);
}
