const std = @import("std");
const srtp = @import("srtp_bindings.zig");
const DtlsTransport = @import("dtls_transport.zig").DtlsTransport;
const SrtpKeyingMaterial = @import("dtls_transport.zig").SrtpKeyingMaterial;

const log = std.log.scoped(.srtp);

pub const SrtpSession = struct {
    session: srtp.srtp_t,
    key_buf: []u8,

    /// Create an SRTP session from DTLS keying material
    /// is_inbound: true for decrypting incoming packets, false for encrypting outgoing
    pub fn init(keying: SrtpKeyingMaterial, is_inbound: bool) !SrtpSession {
        var policy: srtp.srtp_policy_t = std.mem.zeroes(srtp.srtp_policy_t);

        // Set crypto policy for RTP and RTCP
        srtp.srtp_crypto_policy_set_aes_cm_128_hmac_sha1_80(&policy.rtp);
        srtp.srtp_crypto_policy_set_aes_cm_128_hmac_sha1_80(&policy.rtcp);

        // Build the key: key(16) + salt(14) = 30 bytes
        const key_buf = try std.heap.c_allocator.alloc(u8, 30);
        errdefer std.heap.c_allocator.free(key_buf);
        if (is_inbound) {
            @memcpy(key_buf[0..16], &keying.client_write_key);
            @memcpy(key_buf[16..30], &keying.client_write_salt);
        } else {
            @memcpy(key_buf[0..16], &keying.server_write_key);
            @memcpy(key_buf[16..30], &keying.server_write_salt);
        }

        policy.key = key_buf.ptr;
        policy.ssrc.type = if (is_inbound) srtp.ssrc_any_inbound else srtp.ssrc_any_outbound;
        policy.ssrc.value = 0;
        policy.next = null;

        var session: srtp.srtp_t = undefined;
        const status = srtp.srtp_create(&session, &policy);
        if (status != srtp.srtp_err_status_ok) {
            log.err("srtp_create failed with status: {d}", .{status});
            return error.SrtpCreateFailed;
        }

        log.info("SRTP session created (inbound={any})", .{is_inbound});
        return SrtpSession{
            .session = session,
            .key_buf = key_buf,
        };
    }

    pub fn deinit(self: *SrtpSession) void {
        _ = srtp.srtp_dealloc(self.session);
        std.heap.c_allocator.free(self.key_buf);
    }

    /// Decrypt an SRTP packet in-place
    /// Returns the length of the decrypted RTP packet
    pub fn unprotectRtp(self: *SrtpSession, data: []u8, len: *usize) !void {
        var pkt_len: c_int = @intCast(len.*);
        const status = srtp.srtp_unprotect(self.session, data.ptr, &pkt_len);
        if (status != srtp.srtp_err_status_ok) {
            return error.SrtpUnprotectFailed;
        }
        len.* = @intCast(pkt_len);
    }

    /// Encrypt an RTP packet in-place (buffer must have room for auth tag)
    pub fn protectRtp(self: *SrtpSession, data: []u8, len: *usize) !void {
        var pkt_len: c_int = @intCast(len.*);
        const status = srtp.srtp_protect(self.session, data.ptr, &pkt_len);
        if (status != srtp.srtp_err_status_ok) {
            return error.SrtpProtectFailed;
        }
        len.* = @intCast(pkt_len);
    }

    /// Decrypt an SRTCP packet in-place
    pub fn unprotectRtcp(self: *SrtpSession, data: []u8, len: *usize) !void {
        var pkt_len: c_int = @intCast(len.*);
        const status = srtp.srtp_unprotect_rtcp(self.session, data.ptr, &pkt_len);
        if (status != srtp.srtp_err_status_ok) {
            return error.SrtcpUnprotectFailed;
        }
        len.* = @intCast(pkt_len);
    }

    /// Encrypt an RTCP packet in-place (buffer must have room for auth tag)
    pub fn protectRtcp(self: *SrtpSession, data: []u8, len: *usize) !void {
        var pkt_len: c_int = @intCast(len.*);
        const status = srtp.srtp_protect_rtcp(self.session, data.ptr, &pkt_len);
        if (status != srtp.srtp_err_status_ok) {
            return error.SrtcpProtectFailed;
        }
        len.* = @intCast(pkt_len);
    }
};
