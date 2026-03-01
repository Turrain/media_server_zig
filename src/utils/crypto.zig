const std = @import("std");

/// Generate cryptographically random bytes
pub fn randomBytes(buf: []u8) void {
    std.crypto.random.bytes(buf);
}

/// Generate a random u32
pub fn randomU32() u32 {
    return std.crypto.random.int(u32);
}

/// Generate a random u64
pub fn randomU64() u64 {
    return std.crypto.random.int(u64);
}

/// Compute HMAC-SHA1 (used for STUN MESSAGE-INTEGRITY)
pub fn hmacSha1(key: []const u8, data: []const u8) [20]u8 {
    var out: [20]u8 = undefined;
    var h = HmacSha1.init(key);
    h.update(data);
    h.final(&out);
    return out;
}

pub const HmacSha1 = std.crypto.auth.hmac.HmacSha1;

/// Compute CRC32 for STUN FINGERPRINT attribute
/// STUN uses CRC-32 per RFC 5389 (ISO 3309 / ITU-T V.42 polynomial)
pub fn crc32(data: []const u8) u32 {
    return std.hash.crc.Crc32IsoHdlc.hash(data);
}

/// Generate a random ICE ufrag (4+ chars)
pub fn generateIceUfrag() [8]u8 {
    const chars = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789+/";
    var buf: [8]u8 = undefined;
    for (&buf) |*b| {
        b.* = chars[std.crypto.random.intRangeAtMost(u8, 0, chars.len - 1)];
    }
    return buf;
}

/// Generate a random ICE pwd (22+ chars)
pub fn generateIcePwd() [24]u8 {
    const chars = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789+/";
    var buf: [24]u8 = undefined;
    for (&buf) |*b| {
        b.* = chars[std.crypto.random.intRangeAtMost(u8, 0, chars.len - 1)];
    }
    return buf;
}

test "crc32" {
    const data = "hello";
    const result = crc32(data);
    try std.testing.expect(result != 0);
}

test "hmac_sha1" {
    const key = "test-key";
    const data = "test-data";
    var h = HmacSha1.init(key);
    h.update(data);
    var out: [20]u8 = undefined;
    h.final(&out);
    try std.testing.expect(out[0] != 0 or out[1] != 0);
}
