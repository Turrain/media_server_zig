const std = @import("std");

pub const CandidateType = enum {
    host,
    srflx,
    prflx,
    relay,
};

pub const Candidate = struct {
    foundation: []const u8,
    component: u8, // 1 = RTP, 2 = RTCP
    transport: []const u8, // "udp"
    priority: u32,
    address: std.net.Address,
    candidate_type: CandidateType,

    /// Format as SDP a=candidate line
    pub fn toSdp(self: *const Candidate, buf: []u8) ![]const u8 {
        const addr_str = switch (self.address.any.family) {
            std.posix.AF.INET => blk: {
                const sin: *const std.posix.sockaddr.in = @ptrCast(&self.address.any);
                const bytes: [4]u8 = @bitCast(sin.addr);
                break :blk std.fmt.bufPrint(buf[0..64], "{d}.{d}.{d}.{d}", .{
                    bytes[0], bytes[1], bytes[2], bytes[3],
                }) catch return error.BufferTooSmall;
            },
            else => return error.UnsupportedAddressFamily,
        };

        const port = self.address.getPort();
        const type_str: []const u8 = switch (self.candidate_type) {
            .host => "host",
            .srflx => "srflx",
            .prflx => "prflx",
            .relay => "relay",
        };

        const result = std.fmt.bufPrint(buf, "candidate:{s} {d} {s} {d} {s} {d} typ {s}", .{
            self.foundation,
            self.component,
            self.transport,
            self.priority,
            addr_str,
            port,
            type_str,
        }) catch return error.BufferTooSmall;

        return result;
    }
};

/// Calculate ICE candidate priority per RFC 8445 Section 5.1.2.1
/// priority = (2^24) * type_preference + (2^8) * local_preference + (2^0) * (256 - component_id)
pub fn calculatePriority(candidate_type: CandidateType, component: u8) u32 {
    const type_preference: u32 = switch (candidate_type) {
        .host => 126,
        .srflx => 100,
        .prflx => 110,
        .relay => 0,
    };
    const local_preference: u32 = 65535; // single interface
    return (type_preference << 24) | (local_preference << 8) | (256 - @as(u32, component));
}
