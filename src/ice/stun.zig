const std = @import("std");
const crypto = @import("../utils/crypto.zig");

const log = std.log.scoped(.stun);

// STUN message types (RFC 5389)
pub const MessageType = enum(u16) {
    binding_request = 0x0001,
    binding_response = 0x0101,
    binding_error_response = 0x0111,
    binding_indication = 0x0011,
    _,
};

// STUN attribute types
pub const AttributeType = enum(u16) {
    mapped_address = 0x0001,
    username = 0x0006,
    message_integrity = 0x0008,
    error_code = 0x0009,
    unknown_attributes = 0x000A,
    realm = 0x0014,
    nonce = 0x0015,
    xor_mapped_address = 0x0020,
    software = 0x8022,
    fingerprint = 0x8028,
    priority = 0x0024,
    use_candidate = 0x0025,
    ice_controlled = 0x8029,
    ice_controlling = 0x802A,
    _,
};

pub const MAGIC_COOKIE: u32 = 0x2112A442;
pub const HEADER_SIZE: usize = 20;
pub const FINGERPRINT_XOR: u32 = 0x5354554E; // "STUN" in ASCII

pub const Attribute = struct {
    attr_type: AttributeType,
    value: []const u8,
};

pub const Message = struct {
    msg_type: MessageType,
    length: u16,
    transaction_id: [12]u8,
    attributes: std.ArrayListUnmanaged(Attribute),
    raw: []const u8,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *Message) void {
        self.attributes.deinit(self.allocator);
    }

    /// Get the first attribute of the given type
    pub fn getAttribute(self: *const Message, attr_type: AttributeType) ?[]const u8 {
        for (self.attributes.items) |attr| {
            if (attr.attr_type == attr_type) return attr.value;
        }
        return null;
    }

    /// Get USERNAME attribute as string
    pub fn getUsername(self: *const Message) ?[]const u8 {
        return self.getAttribute(.username);
    }

    /// Get PRIORITY attribute value
    pub fn getPriority(self: *const Message) ?u32 {
        const val = self.getAttribute(.priority) orelse return null;
        if (val.len < 4) return null;
        return std.mem.readInt(u32, val[0..4], .big);
    }

    /// Check if USE-CANDIDATE attribute is present
    pub fn hasUseCandidate(self: *const Message) bool {
        return self.getAttribute(.use_candidate) != null;
    }

    /// Get ICE-CONTROLLING tie-breaker value
    pub fn getIceControlling(self: *const Message) ?u64 {
        const val = self.getAttribute(.ice_controlling) orelse return null;
        if (val.len < 8) return null;
        return std.mem.readInt(u64, val[0..8], .big);
    }

    /// Get ICE-CONTROLLED tie-breaker value
    pub fn getIceControlled(self: *const Message) ?u64 {
        const val = self.getAttribute(.ice_controlled) orelse return null;
        if (val.len < 8) return null;
        return std.mem.readInt(u64, val[0..8], .big);
    }

    /// Validate MESSAGE-INTEGRITY using HMAC-SHA1 with the given key
    pub fn validateIntegrity(self: *const Message, key: []const u8) bool {
        const integrity_value = self.getAttribute(.message_integrity) orelse return false;
        if (integrity_value.len != 20) return false;

        // Find offset of MESSAGE-INTEGRITY attribute in raw data
        // The HMAC is computed over the STUN message up to (but not including)
        // the MESSAGE-INTEGRITY attribute, with the message length adjusted
        // to point to the end of MESSAGE-INTEGRITY
        const mi_offset = findAttributeOffset(self.raw, .message_integrity) orelse return false;

        // Construct the data to HMAC: header with adjusted length + attributes before MI
        var hmac_data: [4096]u8 = undefined;
        if (mi_offset + 24 > 4096 or mi_offset < HEADER_SIZE) return false;

        // Copy header
        @memcpy(hmac_data[0..HEADER_SIZE], self.raw[0..HEADER_SIZE]);

        // Adjust length to include up to end of MESSAGE-INTEGRITY (24 bytes = 4 type + 4 length-padding + 20 value... actually 4 + 20 = 24)
        // Length field = mi_offset - HEADER_SIZE + 24 (size of MI attribute = 4 header + 20 value)
        const adjusted_length: u16 = @intCast(mi_offset - HEADER_SIZE + 24);
        std.mem.writeInt(u16, hmac_data[2..4], adjusted_length, .big);

        // Copy attributes up to MI
        @memcpy(hmac_data[HEADER_SIZE..mi_offset], self.raw[HEADER_SIZE..mi_offset]);

        // Compute HMAC-SHA1
        var hmac = crypto.HmacSha1.init(key);
        hmac.update(hmac_data[0..mi_offset]);
        var computed: [20]u8 = undefined;
        hmac.final(&computed);

        return std.mem.eql(u8, &computed, integrity_value);
    }

    /// Validate FINGERPRINT attribute (CRC32 XOR 0x5354554E)
    pub fn validateFingerprint(self: *const Message) bool {
        const fp_value = self.getAttribute(.fingerprint) orelse return false;
        if (fp_value.len != 4) return false;

        const expected_fp = std.mem.readInt(u32, fp_value[0..4], .big);

        // Find offset of FINGERPRINT in raw data
        const fp_offset = findAttributeOffset(self.raw, .fingerprint) orelse return false;

        // CRC32 is computed over everything before the FINGERPRINT attribute
        // with the message length adjusted to include the FINGERPRINT
        var crc_data: [4096]u8 = undefined;
        if (fp_offset > 4096 or fp_offset < HEADER_SIZE) return false;

        @memcpy(crc_data[0..fp_offset], self.raw[0..fp_offset]);

        // Adjust length to include FINGERPRINT (8 bytes = 4 header + 4 value)
        const adjusted_length: u16 = @intCast(fp_offset - HEADER_SIZE + 8);
        std.mem.writeInt(u16, crc_data[2..4], adjusted_length, .big);

        const computed_crc = crypto.crc32(crc_data[0..fp_offset]) ^ FINGERPRINT_XOR;
        return computed_crc == expected_fp;
    }
};

/// Find the byte offset of a specific attribute in raw STUN message data
fn findAttributeOffset(raw: []const u8, target: AttributeType) ?usize {
    if (raw.len < HEADER_SIZE) return null;

    var offset: usize = HEADER_SIZE;
    while (offset + 4 <= raw.len) {
        const attr_type_val = std.mem.readInt(u16, raw[offset..][0..2], .big);
        const attr_len = std.mem.readInt(u16, raw[offset + 2 ..][0..2], .big);

        if (attr_type_val == @intFromEnum(target)) {
            return offset;
        }

        // Advance past this attribute (4-byte aligned)
        const padded_len = (attr_len + 3) & ~@as(u16, 3);
        offset += 4 + padded_len;
    }
    return null;
}

/// Parse a STUN message from raw bytes
pub fn parse(allocator: std.mem.Allocator, data: []const u8) !Message {
    if (data.len < HEADER_SIZE) return error.MessageTooShort;

    // First two bits must be 0 (per RFC 5389)
    if (data[0] & 0xC0 != 0) return error.InvalidStunMessage;

    const msg_type: MessageType = @enumFromInt(std.mem.readInt(u16, data[0..2], .big));
    const length = std.mem.readInt(u16, data[2..4], .big);
    const magic = std.mem.readInt(u32, data[4..8], .big);

    if (magic != MAGIC_COOKIE) return error.InvalidMagicCookie;

    // Message length must be multiple of 4
    if (length % 4 != 0) return error.InvalidLength;

    if (data.len < HEADER_SIZE + length) return error.MessageTruncated;

    var transaction_id: [12]u8 = undefined;
    @memcpy(&transaction_id, data[8..20]);

    // Parse attributes
    var attributes: std.ArrayListUnmanaged(Attribute) = .empty;
    errdefer attributes.deinit(allocator);

    var offset: usize = HEADER_SIZE;
    const end = HEADER_SIZE + length;

    while (offset + 4 <= end) {
        const attr_type: AttributeType = @enumFromInt(std.mem.readInt(u16, data[offset..][0..2], .big));
        const attr_len = std.mem.readInt(u16, data[offset + 2 ..][0..2], .big);

        if (offset + 4 + attr_len > end) return error.AttributeTruncated;

        try attributes.append(allocator, .{
            .attr_type = attr_type,
            .value = data[offset + 4 .. offset + 4 + attr_len],
        });

        // Advance past attribute (4-byte aligned)
        const padded_len: usize = (attr_len + 3) & ~@as(usize, 3);
        offset += 4 + padded_len;
    }

    return Message{
        .msg_type = msg_type,
        .length = length,
        .transaction_id = transaction_id,
        .attributes = attributes,
        .raw = data[0 .. HEADER_SIZE + length],
        .allocator = allocator,
    };
}

/// Build a STUN binding success response
pub fn buildBindingResponse(
    buf: []u8,
    transaction_id: [12]u8,
    remote_addr: std.net.Address,
    key: []const u8,
) !usize {
    if (buf.len < 256) return error.BufferTooSmall;

    var offset: usize = HEADER_SIZE;

    // Write header placeholder (we'll fill in length later)
    std.mem.writeInt(u16, buf[0..2], @intFromEnum(MessageType.binding_response), .big);
    // length placeholder
    std.mem.writeInt(u16, buf[2..4], 0, .big);
    std.mem.writeInt(u32, buf[4..8], MAGIC_COOKIE, .big);
    @memcpy(buf[8..20], &transaction_id);

    // XOR-MAPPED-ADDRESS attribute
    offset = try writeXorMappedAddress(buf, offset, remote_addr, transaction_id);

    // SOFTWARE attribute (optional but nice)
    offset = try writeStringAttribute(buf, offset, .software, "zig-media-server");

    // MESSAGE-INTEGRITY attribute
    // First update length to include MI (24 bytes: 4 header + 20 value)
    const mi_length: u16 = @intCast(offset - HEADER_SIZE + 24);
    std.mem.writeInt(u16, buf[2..4], mi_length, .big);

    // Compute HMAC-SHA1 over message up to this point
    var hmac = crypto.HmacSha1.init(key);
    hmac.update(buf[0..offset]);
    var hmac_result: [20]u8 = undefined;
    hmac.final(&hmac_result);

    // Write MI attribute
    std.mem.writeInt(u16, buf[offset..][0..2], @intFromEnum(AttributeType.message_integrity), .big);
    std.mem.writeInt(u16, buf[offset + 2 ..][0..2], 20, .big);
    @memcpy(buf[offset + 4 .. offset + 24], &hmac_result);
    offset += 24;

    // FINGERPRINT attribute
    // Update length to include FINGERPRINT (8 bytes: 4 header + 4 value)
    const fp_length: u16 = @intCast(offset - HEADER_SIZE + 8);
    std.mem.writeInt(u16, buf[2..4], fp_length, .big);

    const crc = crypto.crc32(buf[0..offset]) ^ FINGERPRINT_XOR;

    std.mem.writeInt(u16, buf[offset..][0..2], @intFromEnum(AttributeType.fingerprint), .big);
    std.mem.writeInt(u16, buf[offset + 2 ..][0..2], 4, .big);
    std.mem.writeInt(u32, buf[offset + 4 ..][0..4], crc, .big);
    offset += 8;

    // Final length update
    std.mem.writeInt(u16, buf[2..4], @intCast(offset - HEADER_SIZE), .big);

    return offset;
}

/// Write XOR-MAPPED-ADDRESS attribute (RFC 5389 Section 15.2)
fn writeXorMappedAddress(
    buf: []u8,
    offset: usize,
    addr: std.net.Address,
    transaction_id: [12]u8,
) !usize {
    var pos = offset;

    std.mem.writeInt(u16, buf[pos..][0..2], @intFromEnum(AttributeType.xor_mapped_address), .big);

    switch (addr.any.family) {
        std.posix.AF.INET => {
            const sin: *const std.posix.sockaddr.in = @alignCast(@ptrCast(&addr.any));
            const port = std.mem.bigToNative(u16, sin.port);
            const ip_bytes: [4]u8 = @bitCast(sin.addr);

            // Attribute length: 8 bytes (1 reserved + 1 family + 2 port + 4 address)
            std.mem.writeInt(u16, buf[pos + 2 ..][0..2], 8, .big);

            buf[pos + 4] = 0; // reserved
            buf[pos + 5] = 0x01; // IPv4 family
            // XOR port with top 16 bits of magic cookie
            std.mem.writeInt(u16, buf[pos + 6 ..][0..2], port ^ @as(u16, @truncate(MAGIC_COOKIE >> 16)), .big);
            // XOR address with magic cookie
            const magic_bytes: [4]u8 = @bitCast(std.mem.nativeToBig(u32, MAGIC_COOKIE));
            buf[pos + 8] = ip_bytes[0] ^ magic_bytes[0];
            buf[pos + 9] = ip_bytes[1] ^ magic_bytes[1];
            buf[pos + 10] = ip_bytes[2] ^ magic_bytes[2];
            buf[pos + 11] = ip_bytes[3] ^ magic_bytes[3];

            pos += 12;
        },
        std.posix.AF.INET6 => {
            const sin6: *const std.posix.sockaddr.in6 = @alignCast(@ptrCast(&addr.any));
            const port = std.mem.bigToNative(u16, sin6.port);

            // Attribute length: 20 bytes (1 reserved + 1 family + 2 port + 16 address)
            std.mem.writeInt(u16, buf[pos + 2 ..][0..2], 20, .big);

            buf[pos + 4] = 0; // reserved
            buf[pos + 5] = 0x02; // IPv6 family
            std.mem.writeInt(u16, buf[pos + 6 ..][0..2], port ^ @as(u16, @truncate(MAGIC_COOKIE >> 16)), .big);

            // XOR with magic cookie + transaction ID
            const magic_bytes: [4]u8 = @bitCast(std.mem.nativeToBig(u32, MAGIC_COOKIE));
            var xor_key: [16]u8 = undefined;
            @memcpy(xor_key[0..4], &magic_bytes);
            @memcpy(xor_key[4..16], &transaction_id);

            for (0..16) |i| {
                buf[pos + 8 + i] = sin6.addr[i] ^ xor_key[i];
            }

            pos += 24; // 4 header + 20 value
        },
        else => return error.UnsupportedAddressFamily,
    }

    return pos;
}

/// Write a string attribute with padding
fn writeStringAttribute(buf: []u8, offset: usize, attr_type: AttributeType, value: []const u8) !usize {
    var pos = offset;

    std.mem.writeInt(u16, buf[pos..][0..2], @intFromEnum(attr_type), .big);
    std.mem.writeInt(u16, buf[pos + 2 ..][0..2], @intCast(value.len), .big);
    @memcpy(buf[pos + 4 .. pos + 4 + value.len], value);
    pos += 4 + value.len;

    // Pad to 4-byte boundary
    const padding = (4 - (value.len % 4)) % 4;
    for (0..padding) |i| {
        buf[pos + i] = 0;
    }
    pos += padding;

    return pos;
}

/// Build a STUN binding error response
pub fn buildBindingErrorResponse(
    buf: []u8,
    transaction_id: [12]u8,
    error_code: u16,
    reason: []const u8,
) !usize {
    if (buf.len < 128) return error.BufferTooSmall;

    var offset: usize = HEADER_SIZE;

    // Header
    std.mem.writeInt(u16, buf[0..2], @intFromEnum(MessageType.binding_error_response), .big);
    std.mem.writeInt(u32, buf[4..8], MAGIC_COOKIE, .big);
    @memcpy(buf[8..20], &transaction_id);

    // ERROR-CODE attribute (RFC 5389 Section 15.6)
    std.mem.writeInt(u16, buf[offset..][0..2], @intFromEnum(AttributeType.error_code), .big);
    const err_value_len: u16 = @intCast(4 + reason.len);
    const padded_reason = (reason.len + 3) & ~@as(usize, 3);
    std.mem.writeInt(u16, buf[offset + 2 ..][0..2], err_value_len, .big);

    buf[offset + 4] = 0; // reserved
    buf[offset + 5] = 0; // reserved
    buf[offset + 6] = @intCast(error_code / 100); // class
    buf[offset + 7] = @intCast(error_code % 100); // number
    @memcpy(buf[offset + 8 .. offset + 8 + reason.len], reason);

    // Zero-fill padding
    for (0..(padded_reason - reason.len)) |i| {
        buf[offset + 8 + reason.len + i] = 0;
    }

    offset += 8 + padded_reason;

    // Final length
    std.mem.writeInt(u16, buf[2..4], @intCast(offset - HEADER_SIZE), .big);

    return offset;
}

/// Check if a byte buffer looks like a STUN message (first byte 0-3 per RFC 7983)
pub fn isStun(data: []const u8) bool {
    if (data.len < HEADER_SIZE) return false;
    // First two bits must be 0
    if (data[0] & 0xC0 != 0) return false;
    // Check magic cookie
    const magic = std.mem.readInt(u32, data[4..8], .big);
    return magic == MAGIC_COOKIE;
}

// --- Tests ---

test "parse_binding_request" {
    // Minimal STUN binding request: 20 byte header, no attributes
    var msg_bytes: [20]u8 = undefined;
    // Type: Binding Request (0x0001)
    std.mem.writeInt(u16, msg_bytes[0..2], 0x0001, .big);
    // Length: 0
    std.mem.writeInt(u16, msg_bytes[2..4], 0, .big);
    // Magic cookie
    std.mem.writeInt(u32, msg_bytes[4..8], MAGIC_COOKIE, .big);
    // Transaction ID
    for (0..12) |i| {
        msg_bytes[8 + i] = @intCast(i + 1);
    }

    var msg = try parse(std.testing.allocator, &msg_bytes);
    defer msg.deinit();

    try std.testing.expectEqual(MessageType.binding_request, msg.msg_type);
    try std.testing.expectEqual(@as(u16, 0), msg.length);
    try std.testing.expectEqual(@as(usize, 0), msg.attributes.items.len);
}

test "parse_with_username_attribute" {
    const allocator = std.testing.allocator;

    // Build a STUN message with USERNAME attribute
    var buf: [128]u8 = undefined;
    // Header
    std.mem.writeInt(u16, buf[0..2], 0x0001, .big); // Binding Request
    std.mem.writeInt(u32, buf[4..8], MAGIC_COOKIE, .big);
    for (0..12) |i| buf[8 + i] = @intCast(i);

    // USERNAME attribute: "testuser"
    const username = "testuser";
    std.mem.writeInt(u16, buf[20..22], @intFromEnum(AttributeType.username), .big);
    std.mem.writeInt(u16, buf[22..24], @intCast(username.len), .big);
    @memcpy(buf[24 .. 24 + username.len], username);
    // No padding needed since 8 is already 4-byte aligned

    // Set message length
    std.mem.writeInt(u16, buf[2..4], @intCast(4 + username.len), .big);

    var msg = try parse(allocator, buf[0 .. 20 + 4 + username.len]);
    defer msg.deinit();

    try std.testing.expectEqual(@as(usize, 1), msg.attributes.items.len);
    const got_username = msg.getUsername().?;
    try std.testing.expectEqualStrings("testuser", got_username);
}

test "build_binding_response" {
    const allocator = std.testing.allocator;

    var txn_id: [12]u8 = undefined;
    for (0..12) |i| txn_id[i] = @intCast(i + 0x10);

    const addr = try std.net.Address.parseIp4("192.168.1.100", 12345);

    var response_buf: [512]u8 = undefined;
    const len = try buildBindingResponse(&response_buf, txn_id, addr, "testkey");

    // Parse the response back
    var parsed = try parse(allocator, response_buf[0..len]);
    defer parsed.deinit();

    try std.testing.expectEqual(MessageType.binding_response, parsed.msg_type);

    // Should have XOR-MAPPED-ADDRESS, SOFTWARE, MESSAGE-INTEGRITY, FINGERPRINT
    try std.testing.expect(parsed.getAttribute(.xor_mapped_address) != null);
    try std.testing.expect(parsed.getAttribute(.software) != null);
    try std.testing.expect(parsed.getAttribute(.message_integrity) != null);
    try std.testing.expect(parsed.getAttribute(.fingerprint) != null);

    // Verify fingerprint
    try std.testing.expect(parsed.validateFingerprint());

    // Verify message integrity
    try std.testing.expect(parsed.validateIntegrity("testkey"));
}

test "isStun" {
    // Valid STUN
    var valid: [20]u8 = undefined;
    valid[0] = 0x00;
    valid[1] = 0x01;
    std.mem.writeInt(u16, valid[2..4], 0, .big);
    std.mem.writeInt(u32, valid[4..8], MAGIC_COOKIE, .big);
    try std.testing.expect(isStun(&valid));

    // Not STUN (first byte > 3)
    var not_stun: [20]u8 = undefined;
    not_stun[0] = 0x80; // RTP range
    try std.testing.expect(!isStun(&not_stun));
}

test "build_binding_error_response" {
    var buf: [256]u8 = undefined;
    var txn_id: [12]u8 = undefined;
    for (0..12) |i| txn_id[i] = @intCast(i);

    const len = try buildBindingErrorResponse(&buf, txn_id, 401, "Unauthorized");
    try std.testing.expect(len > HEADER_SIZE);

    var parsed = try parse(std.testing.allocator, buf[0..len]);
    defer parsed.deinit();

    try std.testing.expectEqual(MessageType.binding_error_response, parsed.msg_type);
    const err_attr = parsed.getAttribute(.error_code).?;
    try std.testing.expectEqual(@as(u8, 4), err_attr[2]); // class = 4
    try std.testing.expectEqual(@as(u8, 1), err_attr[3]); // number = 1
}
