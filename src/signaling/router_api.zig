const std = @import("std");
const http = @import("http_server.zig");
const RoomManager = @import("../room/room.zig").RoomManager;
const codecs = @import("../rtp/codecs.zig");
const sdp = @import("../sdp/sdp.zig");
const DtlsContext = @import("../dtls/dtls_transport.zig").DtlsContext;
const IceServer = @import("../ice/ice_server.zig").IceServer;

const log = std.log.scoped(.api);

pub const ApiContext = struct {
    room_mgr: *RoomManager,
    allocator: std.mem.Allocator,
    ice_ufrag: []const u8,
    ice_pwd: []const u8,
    fingerprint: []const u8,
    server_ip: []const u8,
    media_port: u16,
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
        !req.pathMatches("/rooms/*/capabilities"))
    {
        return handleGetRoom(ctx, req, resp_buf);
    }

    if (req.pathMatches("/rooms/*/peers") and req.method == .POST) {
        return handleJoinRoom(ctx, req, resp_buf);
    }

    if (req.pathMatches("/rooms/*/peers/*") and req.method == .DELETE) {
        return handleLeaveRoom(ctx, req, resp_buf);
    }

    if (req.pathMatches("/rooms/*/peers/*/produce") and req.method == .POST) {
        return handleProduce(ctx, req, resp_buf);
    }

    if (req.pathMatches("/rooms/*/peers/*/consume") and req.method == .POST) {
        return handleConsume(ctx, req, resp_buf);
    }

    if (req.pathMatches("/rooms/*/capabilities") and req.method == .GET) {
        return handleGetCapabilities(ctx, resp_buf);
    }

    // SDP offer/answer endpoint
    if (req.pathMatches("/rooms/*/peers/*/sdp/offer") and req.method == .POST) {
        return handleSdpOffer(ctx, req, resp_buf);
    }

    const resp = http.Response.json(404, "{\"error\":\"not found\"}");
    return resp.serialize(resp_buf);
}

fn handleCreateRoom(ctx: *ApiContext, req: *const http.Request, resp_buf: []u8) ![]const u8 {
    // Parse room ID from body: {"roomId": "..."}
    const room_id = extractJsonString(req.body, "roomId") orelse {
        const resp = http.Response.json(400, "{\"error\":\"missing roomId\"}");
        return resp.serialize(resp_buf);
    };

    _ = ctx.room_mgr.createRoom(room_id) catch {
        const resp = http.Response.json(400, "{\"error\":\"room already exists\"}");
        return resp.serialize(resp_buf);
    };

    var body_buf: [256]u8 = undefined;
    const body = std.fmt.bufPrint(&body_buf, "{{\"roomId\":\"{s}\"}}", .{room_id}) catch {
        const resp = http.Response.json(500, "{\"error\":\"internal error\"}");
        return resp.serialize(resp_buf);
    };

    const resp = http.Response.json(201, body);
    return resp.serialize(resp_buf);
}

fn handleListRooms(ctx: *ApiContext, resp_buf: []u8) ![]const u8 {
    var body_buf: [4096]u8 = undefined;
    var stream = std.io.fixedBufferStream(&body_buf);
    const w = stream.writer();

    try w.writeAll("{\"rooms\":[");
    var iter = ctx.room_mgr.rooms.iterator();
    var first = true;
    while (iter.next()) |entry| {
        if (!first) try w.writeAll(",");
        const room = entry.value_ptr.*;
        try w.print("{{\"id\":\"{s}\",\"peers\":{d}}}", .{
            room.id,
            room.peerCount(),
        });
        first = false;
    }
    try w.writeAll("]}");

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
    const w = stream.writer();

    try w.print("{{\"id\":\"{s}\",\"peers\":{d}}}", .{ room.id, room.peerCount() });

    const resp = http.Response.json(200, stream.getWritten());
    return resp.serialize(resp_buf);
}

fn handleJoinRoom(ctx: *ApiContext, req: *const http.Request, resp_buf: []u8) ![]const u8 {
    const room_id = getPathSegment(req.path, 1) orelse {
        const resp = http.Response.json(400, "{\"error\":\"invalid path\"}");
        return resp.serialize(resp_buf);
    };

    const peer_id = extractJsonString(req.body, "peerId") orelse {
        const resp = http.Response.json(400, "{\"error\":\"missing peerId\"}");
        return resp.serialize(resp_buf);
    };

    const room = ctx.room_mgr.getRoom(room_id) orelse {
        const resp = http.Response.json(404, "{\"error\":\"room not found\"}");
        return resp.serialize(resp_buf);
    };

    room.addPeer(peer_id) catch {
        const resp = http.Response.json(400, "{\"error\":\"failed to add peer\"}");
        return resp.serialize(resp_buf);
    };

    // Return existing producers so the new peer can subscribe
    var prod_ids: [64]u32 = undefined;
    const count = room.getAllProducerIds(&prod_ids);

    var body_buf: [4096]u8 = undefined;
    var stream = std.io.fixedBufferStream(&body_buf);
    const w = stream.writer();

    try w.print("{{\"peerId\":\"{s}\",\"existingProducers\":[", .{peer_id});
    for (0..count) |i| {
        if (i > 0) try w.writeAll(",");
        try w.print("{d}", .{prod_ids[i]});
    }
    try w.writeAll("]}");

    const resp = http.Response.json(201, stream.getWritten());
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

    room.removePeer(peer_id);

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

    const kind_str = extractJsonString(req.body, "kind") orelse "audio";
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

    var body_buf: [256]u8 = undefined;
    const body = std.fmt.bufPrint(&body_buf, "{{\"producerId\":{d}}}", .{prod_id}) catch {
        const resp = http.Response.json(500, "{\"error\":\"internal error\"}");
        return resp.serialize(resp_buf);
    };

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

    const prod_id_str = extractJsonString(req.body, "producerId") orelse {
        const resp = http.Response.json(400, "{\"error\":\"missing producerId\"}");
        return resp.serialize(resp_buf);
    };
    const prod_id = std.fmt.parseInt(u32, prod_id_str, 10) catch {
        const resp = http.Response.json(400, "{\"error\":\"invalid producerId\"}");
        return resp.serialize(resp_buf);
    };

    const room = ctx.room_mgr.getRoom(room_id) orelse {
        const resp = http.Response.json(404, "{\"error\":\"room not found\"}");
        return resp.serialize(resp_buf);
    };

    const producer = room.router.getProducer(prod_id) orelse {
        const resp = http.Response.json(404, "{\"error\":\"producer not found\"}");
        return resp.serialize(resp_buf);
    };

    const cons_id = room.createConsumer(peer_id, prod_id, producer.kind, producer.payload_type) catch {
        const resp = http.Response.json(400, "{\"error\":\"failed to create consumer\"}");
        return resp.serialize(resp_buf);
    };

    var body_buf: [256]u8 = undefined;
    const body = std.fmt.bufPrint(&body_buf, "{{\"consumerId\":{d}}}", .{cons_id}) catch {
        const resp = http.Response.json(500, "{\"error\":\"internal error\"}");
        return resp.serialize(resp_buf);
    };

    const resp = http.Response.json(201, body);
    return resp.serialize(resp_buf);
}

fn handleGetCapabilities(ctx: *ApiContext, resp_buf: []u8) ![]const u8 {
    _ = ctx;
    var body_buf: [2048]u8 = undefined;
    var stream = std.io.fixedBufferStream(&body_buf);
    const w = stream.writer();

    try w.writeAll("{\"codecs\":[");
    for (codecs.supported_codecs, 0..) |codec, i| {
        if (i > 0) try w.writeAll(",");
        try w.print("{{\"name\":\"{s}\",\"pt\":{d},\"clockRate\":{d},\"kind\":\"{s}\"}}", .{
            codec.name,
            codec.payload_type,
            codec.clock_rate,
            if (codec.kind == .audio) @as([]const u8, "audio") else "video",
        });
    }
    try w.writeAll("]}");

    const resp = http.Response.json(200, stream.getWritten());
    return resp.serialize(resp_buf);
}

fn handleSdpOffer(ctx: *ApiContext, req: *const http.Request, resp_buf: []u8) ![]const u8 {
    // Parse SDP offer from request body
    const sdp_text = extractJsonString(req.body, "sdp") orelse {
        const resp = http.Response.json(400, "{\"error\":\"missing sdp\"}");
        return resp.serialize(resp_buf);
    };

    var offer = sdp.parse(ctx.allocator, sdp_text) catch {
        const resp = http.Response.json(400, "{\"error\":\"invalid SDP\"}");
        return resp.serialize(resp_buf);
    };
    defer offer.deinit();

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

    // Wrap in JSON response — we need to escape the SDP for JSON
    var body_buf: [16384]u8 = undefined;
    var stream = std.io.fixedBufferStream(&body_buf);
    const w = stream.writer();

    try w.writeAll("{\"type\":\"answer\",\"sdp\":\"");
    // Escape the SDP string for JSON
    for (answer) |c| {
        switch (c) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\r' => try w.writeAll("\\r"),
            '\n' => try w.writeAll("\\n"),
            else => try w.writeByte(c),
        }
    }
    try w.writeAll("\"}");

    const resp = http.Response.json(200, stream.getWritten());
    return resp.serialize(resp_buf);
}

/// Simple JSON string extractor (no full JSON parser needed for our simple payloads)
fn extractJsonString(json: []const u8, key: []const u8) ?[]const u8 {
    // Look for "key":"value" pattern
    var search_buf: [128]u8 = undefined;
    const pattern = std.fmt.bufPrint(&search_buf, "\"{s}\":\"", .{key}) catch return null;

    const start = (std.mem.indexOf(u8, json, pattern) orelse return null) + pattern.len;
    const end = std.mem.indexOf(u8, json[start..], "\"") orelse return null;

    return json[start .. start + end];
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

// --- Tests ---

test "extract_json_string" {
    const json = "{\"roomId\":\"test-123\",\"name\":\"hi\"}";
    const val = extractJsonString(json, "roomId");
    try std.testing.expect(val != null);
    try std.testing.expectEqualStrings("test-123", val.?);

    const name = extractJsonString(json, "name");
    try std.testing.expect(name != null);
    try std.testing.expectEqualStrings("hi", name.?);

    try std.testing.expect(extractJsonString(json, "missing") == null);
}

test "get_path_segment" {
    try std.testing.expectEqualStrings("rooms", getPathSegment("/rooms/abc/peers", 0).?);
    try std.testing.expectEqualStrings("abc", getPathSegment("/rooms/abc/peers", 1).?);
    try std.testing.expectEqualStrings("peers", getPathSegment("/rooms/abc/peers", 2).?);
    try std.testing.expect(getPathSegment("/rooms/abc/peers", 5) == null);
}

test "handle_create_room" {
    const allocator = std.testing.allocator;
    var room_mgr = RoomManager.init(allocator);
    defer room_mgr.deinit();

    var ctx = ApiContext{
        .room_mgr = &room_mgr,
        .allocator = allocator,
        .ice_ufrag = "test",
        .ice_pwd = "testpwd",
        .fingerprint = "sha-256 AA:BB",
        .server_ip = "127.0.0.1",
        .media_port = 4000,
    };

    const raw = "POST /rooms HTTP/1.1\r\nContent-Length: 22\r\n\r\n{\"roomId\":\"my-room-1\"}";
    const parsed = http.parseRequest(raw).?;

    var resp_buf: [4096]u8 = undefined;
    const resp = try handleRequest(&ctx, &parsed.request, &resp_buf);

    try std.testing.expect(std.mem.indexOf(u8, resp, "201 Created") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp, "my-room-1") != null);
    try std.testing.expectEqual(@as(usize, 1), room_mgr.roomCount());
}
