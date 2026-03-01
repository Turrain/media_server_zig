const std = @import("std");

const log = std.log.scoped(.websocket);

const WS_MAGIC_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

pub const Opcode = enum(u4) {
    continuation = 0x0,
    text = 0x1,
    binary = 0x2,
    close = 0x8,
    ping = 0x9,
    pong = 0xA,
    _,
};

pub const Frame = struct {
    fin: bool,
    opcode: Opcode,
    payload: []const u8,
    total_len: usize, // total frame bytes consumed from buffer
};

/// Compute the Sec-WebSocket-Accept header value
pub fn computeAcceptKey(client_key: []const u8, out: []u8) ![]const u8 {
    // Concatenate client key + magic GUID
    var concat_buf: [256]u8 = undefined;
    if (client_key.len + WS_MAGIC_GUID.len > concat_buf.len) return error.KeyTooLong;

    @memcpy(concat_buf[0..client_key.len], client_key);
    @memcpy(concat_buf[client_key.len .. client_key.len + WS_MAGIC_GUID.len], WS_MAGIC_GUID);
    const concat = concat_buf[0 .. client_key.len + WS_MAGIC_GUID.len];

    // SHA-1 hash
    var hash: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(concat, &hash, .{});

    // Base64 encode
    return std.base64.standard.Encoder.encode(out, &hash);
}

/// Build a WebSocket upgrade response
pub fn buildUpgradeResponse(buf: []u8, client_key: []const u8) ![]const u8 {
    var accept_buf: [28]u8 = undefined;
    const accept_key = try computeAcceptKey(client_key, &accept_buf);

    var stream = std.io.fixedBufferStream(buf);
    const w = stream.writer();

    try w.writeAll("HTTP/1.1 101 Switching Protocols\r\n");
    try w.writeAll("Upgrade: websocket\r\n");
    try w.writeAll("Connection: Upgrade\r\n");
    try w.print("Sec-WebSocket-Accept: {s}\r\n", .{accept_key});
    try w.writeAll("Access-Control-Allow-Origin: *\r\n");
    try w.writeAll("\r\n");

    return stream.getWritten();
}

/// Parse a WebSocket frame from raw bytes
/// Returns null if the buffer doesn't contain a complete frame
pub fn parseFrame(data: []const u8) ?Frame {
    if (data.len < 2) return null;

    const fin = data[0] & 0x80 != 0;
    const opcode: Opcode = @enumFromInt(@as(u4, @truncate(data[0] & 0x0F)));
    const masked = data[1] & 0x80 != 0;
    var payload_len: u64 = data[1] & 0x7F;

    var offset: usize = 2;

    if (payload_len == 126) {
        if (data.len < 4) return null;
        payload_len = std.mem.readInt(u16, data[2..4], .big);
        offset = 4;
    } else if (payload_len == 127) {
        if (data.len < 10) return null;
        payload_len = std.mem.readInt(u64, data[2..10], .big);
        offset = 10;
    }

    var mask: [4]u8 = undefined;
    if (masked) {
        if (data.len < offset + 4) return null;
        @memcpy(&mask, data[offset .. offset + 4]);
        offset += 4;
    }

    if (data.len < offset + payload_len) return null;

    const payload_start = offset;
    const total_len = offset + payload_len;

    // Note: for masked data, caller should unmask using unmaskPayload
    return Frame{
        .fin = fin,
        .opcode = opcode,
        .payload = data[payload_start..total_len],
        .total_len = total_len,
    };
}

/// Unmask WebSocket payload in-place (client -> server messages are always masked)
pub fn unmaskPayload(data: []u8, raw_frame: []const u8) void {
    // Find mask position
    if (raw_frame.len < 2) return;
    const masked = raw_frame[1] & 0x80 != 0;
    if (!masked) return;

    const payload_len_field: u64 = raw_frame[1] & 0x7F;
    const mask_offset: usize = if (payload_len_field == 126) 4 else if (payload_len_field == 127) 10 else 2;

    if (raw_frame.len < mask_offset + 4) return;
    const mask = raw_frame[mask_offset .. mask_offset + 4];

    for (data, 0..) |*byte, i| {
        byte.* ^= mask[i % 4];
    }
}

/// Build a WebSocket text frame (server -> client, no masking)
pub fn buildTextFrame(buf: []u8, payload: []const u8) ![]const u8 {
    return buildFrame(buf, .text, payload);
}

/// Build a WebSocket frame (server -> client, no masking)
pub fn buildFrame(buf: []u8, opcode: Opcode, payload: []const u8) ![]const u8 {
    var offset: usize = 0;

    // First byte: FIN + opcode
    buf[0] = 0x80 | @as(u8, @intFromEnum(opcode));
    offset = 1;

    // Payload length
    if (payload.len < 126) {
        buf[1] = @intCast(payload.len);
        offset = 2;
    } else if (payload.len <= 65535) {
        buf[1] = 126;
        std.mem.writeInt(u16, buf[2..4], @intCast(payload.len), .big);
        offset = 4;
    } else {
        buf[1] = 127;
        std.mem.writeInt(u64, buf[2..10], @intCast(payload.len), .big);
        offset = 10;
    }

    // No mask (server to client)
    if (buf.len < offset + payload.len) return error.BufferTooSmall;
    @memcpy(buf[offset .. offset + payload.len], payload);

    return buf[0 .. offset + payload.len];
}

/// Build a close frame
pub fn buildCloseFrame(buf: []u8, code: u16) ![]const u8 {
    var payload: [2]u8 = undefined;
    std.mem.writeInt(u16, &payload, code, .big);
    return buildFrame(buf, .close, &payload);
}

/// Build a pong frame (echo back ping payload)
pub fn buildPongFrame(buf: []u8, ping_payload: []const u8) ![]const u8 {
    return buildFrame(buf, .pong, ping_payload);
}

// --- Tests ---

test "compute_accept_key" {
    // RFC 6455 test vector
    var buf: [28]u8 = undefined;
    const result = try computeAcceptKey("dGhlIHNhbXBsZSBub25jZQ==", &buf);
    try std.testing.expectEqualStrings("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", result);
}

test "parse_unmasked_text_frame" {
    // Simple unmasked text frame "Hi"
    const frame_bytes = [_]u8{
        0x81, // FIN=1, opcode=text
        0x02, // no mask, len=2
        'H', 'i',
    };

    const frame = parseFrame(&frame_bytes).?;
    try std.testing.expect(frame.fin);
    try std.testing.expectEqual(Opcode.text, frame.opcode);
    try std.testing.expectEqualStrings("Hi", frame.payload);
    try std.testing.expectEqual(@as(usize, 4), frame.total_len);
}

test "build_text_frame" {
    var buf: [256]u8 = undefined;
    const frame = try buildTextFrame(&buf, "Hello");

    try std.testing.expectEqual(@as(u8, 0x81), frame[0]); // FIN + text
    try std.testing.expectEqual(@as(u8, 5), frame[1]); // length
    try std.testing.expectEqualStrings("Hello", frame[2..7]);
}

test "build_upgrade_response" {
    var buf: [512]u8 = undefined;
    const resp = try buildUpgradeResponse(&buf, "dGhlIHNhbXBsZSBub25jZQ==");

    try std.testing.expect(std.mem.indexOf(u8, resp, "101 Switching Protocols") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp, "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=") != null);
}

test "parse_incomplete_frame" {
    const partial = [_]u8{ 0x81, 0x05, 'H' }; // says 5 bytes but only 1
    try std.testing.expect(parseFrame(&partial) == null);
}
