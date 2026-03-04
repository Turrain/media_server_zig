const std = @import("std");
const DtlsContext = @import("../dtls/dtls_transport.zig").DtlsContext;
const DtlsTransport = @import("../dtls/dtls_transport.zig").DtlsTransport;
const SrtpSession = @import("../dtls/srtp_session.zig").SrtpSession;
const Room = @import("../room/room.zig").Room;

const log = std.log.scoped(.peer_transport);

/// Context passed to consumer send callbacks so they can SRTP-protect and sendto
pub const ConsumerSendCtx = struct {
    pt: *PeerTransport,
    socket_handle: std.posix.socket_t,
};

/// Per-peer media transport: owns DTLS + SRTP state and remote address
pub const PeerTransport = struct {
    dtls: ?DtlsTransport,
    srtp_recv: ?SrtpSession,
    srtp_send: ?SrtpSession,
    remote_addr: std.posix.sockaddr.storage,
    addr_len: std.posix.socklen_t,
    peer_id: ?[]const u8, // bound lazily on first RTP
    bound_room: ?*Room, // bound lazily with peer_id for fast routing
    send_ctx: ConsumerSendCtx,
    send_ctx_initialized: bool,
    last_decrypt_gen: u32,

    pub fn init(addr: std.posix.sockaddr.storage, addr_len: std.posix.socklen_t) PeerTransport {
        return .{
            .dtls = null,
            .srtp_recv = null,
            .srtp_send = null,
            .remote_addr = addr,
            .addr_len = addr_len,
            .peer_id = null,
            .bound_room = null,
            .send_ctx = undefined,
            .send_ctx_initialized = false,
            .last_decrypt_gen = 0,
        };
    }

    pub fn deinit(self: *PeerTransport, allocator: std.mem.Allocator) void {
        _ = allocator;
        if (self.dtls) |*d| d.deinit();
        if (self.srtp_recv) |*s| s.deinit();
        if (self.srtp_send) |*s| s.deinit();
    }
};

/// Compute a u64 address key from a sockaddr — (IPv4 << 16) | port
pub fn addrKey(addr: *const std.posix.sockaddr.storage) u64 {
    const sa: *const std.posix.sockaddr = @ptrCast(addr);
    if (sa.family == std.posix.AF.INET) {
        const in: *const std.posix.sockaddr.in = @alignCast(@ptrCast(sa));
        const ip: u64 = @intCast(in.addr);
        const port: u64 = @intCast(std.mem.bigToNative(u16, in.port));
        return (ip << 16) | port;
    }
    // Fallback: hash the raw bytes
    return std.hash.Wyhash.hash(0, std.mem.asBytes(addr));
}

/// Try each PeerTransport's SRTP session to decrypt the packet in-place.
/// On success, pkt_buf/pkt_len contain the decrypted data and the matching PT is returned.
/// Used when Chrome sends RTP from a different port than DTLS.
pub fn tryDecryptFind(
    transports: *std.AutoHashMapUnmanaged(u64, *PeerTransport),
    encrypted_data: []const u8,
    pkt_buf: []u8,
    pkt_len: *usize,
    is_rtcp: bool,
    decrypt_gen: u32,
) ?*PeerTransport {
    const orig_len = encrypted_data.len;
    if (orig_len > pkt_buf.len) return null;

    var iter = transports.iterator();
    while (iter.next()) |entry| {
        const pt = entry.value_ptr.*;
        if (pt.srtp_recv == null) continue;
        if (pt.last_decrypt_gen == decrypt_gen) continue;
        pt.last_decrypt_gen = decrypt_gen;

        // Restore original encrypted data for each attempt
        @memcpy(pkt_buf[0..orig_len], encrypted_data);
        pkt_len.* = orig_len;

        if (is_rtcp) {
            pt.srtp_recv.?.unprotectRtcp(pkt_buf, pkt_len) catch continue;
        } else {
            pt.srtp_recv.?.unprotectRtp(pkt_buf, pkt_len) catch continue;
        }
        // Success — this is the right transport
        return pt;
    }
    return null;
}

/// Consumer send callback: SRTP-protect the packet and sendto the peer's address
pub fn consumerSendCallback(data: []u8, len: *usize, ctx_ptr: *anyopaque) void {
    const send_ctx: *ConsumerSendCtx = @alignCast(@ptrCast(ctx_ptr));
    const pt = send_ctx.pt;

    var srtp_send = if (pt.srtp_send) |s| s else {
        log.warn("consumer send callback: no srtp_send", .{});
        return;
    };

    srtp_send.protectRtp(data, len) catch |e| {
        log.warn("SRTP protect failed: {any}", .{e});
        return;
    };

    _ = std.posix.sendto(
        send_ctx.socket_handle,
        data[0..len.*],
        0,
        @ptrCast(&pt.remote_addr),
        pt.addr_len,
    ) catch |e| {
        log.warn("sendto failed: {any}", .{e});
    };
}
