const std = @import("std");
const ssl = @import("openssl_bindings.zig");

const log = std.log.scoped(.dtls);

pub const DtlsState = enum {
    new,
    connecting,
    connected,
    failed,
    closed,
};

pub const DtlsRole = enum {
    server,
    client,
};

/// DTLS keying material extracted after handshake (for SRTP)
pub const SrtpKeyingMaterial = struct {
    client_write_key: [16]u8,
    server_write_key: [16]u8,
    client_write_salt: [14]u8,
    server_write_salt: [14]u8,
};

/// Shared SSL_CTX for all DTLS transports (one per server)
pub const DtlsContext = struct {
    ctx: *ssl.SSL_CTX,
    fingerprint: [32]u8, // SHA-256 fingerprint of server certificate
    fingerprint_len: u32,

    pub fn init() !DtlsContext {
        const method = ssl.DTLS_server_method() orelse return error.DtlsMethodFailed;
        const ctx = ssl.SSL_CTX_new(method) orelse return error.SslCtxCreateFailed;
        errdefer ssl.SSL_CTX_free(ctx);

        // Set SRTP protection profiles
        if (ssl.SSL_CTX_set_tlsext_use_srtp(ctx, "SRTP_AES128_CM_SHA1_80:SRTP_AES128_CM_SHA1_32") != 0) {
            return error.SrtpProfileSetFailed;
        }

        // Generate self-signed EC certificate
        const key = ssl.generateEcKey("prime256v1") orelse return error.KeyGenFailed;
        defer ssl.EVP_PKEY_free(key);

        const x509 = ssl.X509_new() orelse return error.X509CreateFailed;
        defer ssl.X509_free(x509);

        // Set certificate version to v3
        if (ssl.X509_set_version(x509, 2) != 1) return error.X509SetVersionFailed;

        // Set serial number
        if (ssl.ASN1_INTEGER_set(ssl.X509_get_serialNumber(x509), 1) != 1) return error.X509SetSerialFailed;

        // Set validity (not before = now, not after = now + 365 days)
        if (ssl.X509_gmtime_adj(X509_get_notBefore(x509), 0) == null) return error.X509SetNotBeforeFailed;
        if (ssl.X509_gmtime_adj(X509_get_notAfter(x509), 365 * 24 * 60 * 60) == null) return error.X509SetNotAfterFailed;

        // Set public key
        if (ssl.X509_set_pubkey(x509, key) != 1) return error.X509SetPubkeyFailed;

        // Set subject name
        const name = ssl.X509_get_subject_name(x509);
        _ = ssl.X509_NAME_add_entry_by_txt(name, "CN", ssl.MBSTRING_ASC, "zig-media-server", -1, -1, 0);

        // Self-sign: issuer = subject
        if (ssl.X509_set_issuer_name(x509, name) != 1) return error.X509SetIssuerFailed;

        // Sign the certificate
        if (ssl.X509_sign(x509, key, ssl.EVP_sha256()) == 0) return error.X509SignFailed;

        // Use certificate and key in SSL context
        if (ssl.SSL_CTX_use_certificate(ctx, x509) != 1) return error.SslCtxUseCertFailed;
        if (ssl.SSL_CTX_use_PrivateKey(ctx, key) != 1) return error.SslCtxUseKeyFailed;

        // Compute SHA-256 fingerprint
        var fingerprint: [32]u8 = undefined;
        var fp_len: c_uint = 32;
        if (ssl.X509_digest(x509, ssl.EVP_sha256(), &fingerprint, &fp_len) != 1) {
            return error.FingerprintFailed;
        }

        log.info("DTLS context initialized, cert fingerprint computed", .{});

        return DtlsContext{
            .ctx = ctx,
            .fingerprint = fingerprint,
            .fingerprint_len = fp_len,
        };
    }

    pub fn deinit(self: *DtlsContext) void {
        ssl.SSL_CTX_free(self.ctx);
    }

    /// Get the certificate fingerprint as a colon-separated hex string
    /// Format: "sha-256 XX:XX:XX:..."
    pub fn getFingerprintString(self: *const DtlsContext, buf: []u8) ![]const u8 {
        var pos: usize = 0;
        const prefix = "sha-256 ";
        if (buf.len < prefix.len + self.fingerprint_len * 3) return error.BufferTooSmall;

        @memcpy(buf[0..prefix.len], prefix);
        pos = prefix.len;

        for (0..self.fingerprint_len) |i| {
            if (i > 0) {
                buf[pos] = ':';
                pos += 1;
            }
            const hex = "0123456789ABCDEF";
            buf[pos] = hex[self.fingerprint[i] >> 4];
            buf[pos + 1] = hex[self.fingerprint[i] & 0x0F];
            pos += 2;
        }

        return buf[0..pos];
    }
};

/// Per-connection DTLS transport using OpenSSL memory BIOs
pub const DtlsTransport = struct {
    ssl_obj: *ssl.SSL,
    read_bio: *ssl.BIO, // incoming data goes here
    write_bio: *ssl.BIO, // outgoing data comes from here
    state: DtlsState,
    role: DtlsRole,

    pub fn init(dtls_ctx: *const DtlsContext, role: DtlsRole) !DtlsTransport {
        const ssl_obj = ssl.SSL_new(dtls_ctx.ctx) orelse return error.SslCreateFailed;
        errdefer ssl.SSL_free(ssl_obj);

        // Create memory BIO pair
        const read_bio = ssl.BIO_new(ssl.BIO_s_mem()) orelse return error.BioCreateFailed;
        const write_bio = ssl.BIO_new(ssl.BIO_s_mem()) orelse {
            // read_bio will be freed by SSL_free since we already set it
            return error.BioCreateFailed;
        };

        // Set BIOs on SSL object (SSL takes ownership)
        ssl.SSL_set_bio(ssl_obj, read_bio, write_bio);

        // Set role
        switch (role) {
            .server => ssl.SSL_set_accept_state(ssl_obj),
            .client => ssl.SSL_set_connect_state(ssl_obj),
        }

        return DtlsTransport{
            .ssl_obj = ssl_obj,
            .read_bio = read_bio,
            .write_bio = write_bio,
            .state = .new,
            .role = role,
        };
    }

    pub fn deinit(self: *DtlsTransport) void {
        // SSL_free also frees the BIOs
        ssl.SSL_free(self.ssl_obj);
        self.state = .closed;
    }

    /// Feed incoming UDP data into the DTLS transport
    /// Returns outgoing data to send back (handshake messages), or null
    pub fn processIncomingData(self: *DtlsTransport, data: []const u8, out_buf: []u8) !?usize {
        // Write incoming data into the read BIO
        const written = ssl.BIO_write(self.read_bio, data.ptr, @intCast(data.len));
        if (written <= 0) {
            log.warn("BIO_write failed", .{});
            return error.BioWriteFailed;
        }

        if (self.state == .new or self.state == .connecting) {
            self.state = .connecting;
            return try self.driveHandshake(out_buf);
        }

        // If connected, try to read application data (SCTP for data channels)
        // For now we just drain it
        if (self.state == .connected) {
            var app_buf: [4096]u8 = undefined;
            const n = ssl.SSL_read(self.ssl_obj, &app_buf, @intCast(app_buf.len));
            if (n > 0) {
                log.debug("received {d} bytes of DTLS application data", .{n});
            }
            // Check if there's data to send back
            return self.drainWriteBio(out_buf);
        }

        return null;
    }

    /// Drive the DTLS handshake forward
    fn driveHandshake(self: *DtlsTransport, out_buf: []u8) !?usize {
        const ret = ssl.SSL_do_handshake(self.ssl_obj);

        if (ret == 1) {
            // Handshake complete
            self.state = .connected;
            log.info("DTLS handshake completed", .{});
            return self.drainWriteBio(out_buf);
        }

        const err = ssl.SSL_get_error(self.ssl_obj, ret);
        switch (err) {
            ssl.SSL_ERROR_WANT_READ => {
                // Need more data from peer - send what we have
                return self.drainWriteBio(out_buf);
            },
            ssl.SSL_ERROR_WANT_WRITE => {
                return self.drainWriteBio(out_buf);
            },
            ssl.SSL_ERROR_SSL => {
                const err_buf = ssl.getLastError();
                log.err("DTLS handshake SSL error: {s}", .{std.mem.sliceTo(&err_buf, 0)});
                self.state = .failed;
                return error.DtlsHandshakeFailed;
            },
            ssl.SSL_ERROR_SYSCALL => {
                log.err("DTLS handshake syscall error", .{});
                self.state = .failed;
                return error.DtlsHandshakeFailed;
            },
            else => {
                log.err("DTLS handshake unknown error: {d}", .{err});
                self.state = .failed;
                return error.DtlsHandshakeFailed;
            },
        }
    }

    /// Read pending data from the write BIO (data OpenSSL wants to send)
    fn drainWriteBio(self: *DtlsTransport, out_buf: []u8) !?usize {
        const pending = ssl.BIO_ctrl_pending(self.write_bio);
        if (pending == 0) return null;

        if (pending > out_buf.len) return error.OutputBufferTooSmall;

        const n = ssl.BIO_read(self.write_bio, out_buf.ptr, @intCast(out_buf.len));
        if (n <= 0) return null;

        return @intCast(n);
    }

    /// Handle DTLS retransmission timeout
    /// Call this periodically when handshake is in progress
    pub fn handleTimeout(self: *DtlsTransport, out_buf: []u8) !?usize {
        if (self.state != .connecting) return null;

        var tv: ssl.timeval = undefined;
        const has_timeout = ssl.DTLSv1_get_timeout(self.ssl_obj, &tv);
        if (has_timeout == 0) return null;

        // If timeout has expired (tv == 0), handle retransmission
        if (tv.tv_sec == 0 and tv.tv_usec == 0) {
            _ = ssl.DTLSv1_handle_timeout(self.ssl_obj);
            return self.drainWriteBio(out_buf);
        }

        return null;
    }

    /// Extract SRTP keying material after DTLS handshake completes
    pub fn extractSrtpKeyingMaterial(self: *const DtlsTransport) !SrtpKeyingMaterial {
        if (self.state != .connected) return error.DtlsNotConnected;

        // SRTP keying material: client_key(16) + server_key(16) + client_salt(14) + server_salt(14) = 60 bytes
        var keying: [60]u8 = undefined;
        const label = "EXTRACTOR-dtls_srtp";

        const ret = ssl.SSL_export_keying_material(
            self.ssl_obj,
            &keying,
            keying.len,
            label.ptr,
            label.len,
            null,
            0,
            0,
        );

        if (ret != 1) {
            return error.KeyingMaterialExportFailed;
        }

        var material: SrtpKeyingMaterial = undefined;
        @memcpy(&material.client_write_key, keying[0..16]);
        @memcpy(&material.server_write_key, keying[16..32]);
        @memcpy(&material.client_write_salt, keying[32..46]);
        @memcpy(&material.server_write_salt, keying[46..60]);

        return material;
    }

    /// Get the selected SRTP profile name after handshake
    pub fn getSelectedSrtpProfile(self: *const DtlsTransport) ?[]const u8 {
        if (self.state != .connected) return null;
        const profile = ssl.SSL_get_selected_srtp_profile(self.ssl_obj) orelse return null;
        const name_ptr = profile.*.name orelse return null;
        return std.mem.span(name_ptr);
    }

    /// Check if the DTLS handshake is complete
    pub fn isConnected(self: *const DtlsTransport) bool {
        return self.state == .connected;
    }
};

fn X509_get_notBefore(x: *ssl.X509) ?*ssl.ASN1_TIME {
    return ssl.X509_getm_notBefore(x);
}

fn X509_get_notAfter(x: *ssl.X509) ?*ssl.ASN1_TIME {
    return ssl.X509_getm_notAfter(x);
}

test "dtls_context_init" {
    var ctx = try DtlsContext.init();
    defer ctx.deinit();

    // Verify fingerprint was computed
    try std.testing.expect(ctx.fingerprint_len == 32);

    // Get fingerprint string
    var fp_buf: [256]u8 = undefined;
    const fp_str = try ctx.getFingerprintString(&fp_buf);
    try std.testing.expect(std.mem.startsWith(u8, fp_str, "sha-256 "));
    // Should be "sha-256 " + 32 hex pairs with colons = 8 + 32*2 + 31 = 103
    try std.testing.expectEqual(@as(usize, 103), fp_str.len);
}

test "dtls_transport_init" {
    var ctx = try DtlsContext.init();
    defer ctx.deinit();

    var transport = try DtlsTransport.init(&ctx, .server);
    defer transport.deinit();

    try std.testing.expectEqual(DtlsState.new, transport.state);
    try std.testing.expectEqual(DtlsRole.server, transport.role);
}
