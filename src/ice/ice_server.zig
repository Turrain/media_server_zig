const std = @import("std");
const stun = @import("stun.zig");
const candidate = @import("candidate.zig");
const crypto = @import("../utils/crypto.zig");

const log = std.log.scoped(.ice);

pub const IceState = enum {
    new,
    connected,
    completed,
    disconnected,
    closed,
};

pub const IceServer = struct {
    allocator: std.mem.Allocator,
    state: IceState,
    local_ufrag: [8]u8,
    local_pwd: [24]u8,
    remote_ufrag: ?[]const u8,
    remote_pwd: ?[]const u8,
    remote_pwd_owned: ?[]u8,
    remote_ufrag_owned: ?[]u8,
    selected_remote: ?std.net.Address,
    local_candidates: std.ArrayListUnmanaged(candidate.Candidate),

    pub fn init(allocator: std.mem.Allocator) IceServer {
        return .{
            .allocator = allocator,
            .state = .new,
            .local_ufrag = crypto.generateIceUfrag(),
            .local_pwd = crypto.generateIcePwd(),
            .remote_ufrag = null,
            .remote_pwd = null,
            .remote_pwd_owned = null,
            .remote_ufrag_owned = null,
            .selected_remote = null,
            .local_candidates = .empty,
        };
    }

    pub fn deinit(self: *IceServer) void {
        if (self.remote_pwd_owned) |pwd| self.allocator.free(pwd);
        if (self.remote_ufrag_owned) |ufrag| self.allocator.free(ufrag);
        self.local_candidates.deinit(self.allocator);
    }

    /// Set the remote ICE credentials (from SDP)
    pub fn setRemoteCredentials(self: *IceServer, ufrag: []const u8, pwd: []const u8) !void {
        // Free old values if they exist
        if (self.remote_ufrag_owned) |old| self.allocator.free(old);
        if (self.remote_pwd_owned) |old| self.allocator.free(old);

        const ufrag_copy = try self.allocator.alloc(u8, ufrag.len);
        @memcpy(ufrag_copy, ufrag);
        self.remote_ufrag_owned = ufrag_copy;
        self.remote_ufrag = ufrag_copy;

        const pwd_copy = try self.allocator.alloc(u8, pwd.len);
        @memcpy(pwd_copy, pwd);
        self.remote_pwd_owned = pwd_copy;
        self.remote_pwd = pwd_copy;
    }

    /// Add a local candidate (server's own address)
    pub fn addLocalCandidate(self: *IceServer, addr: std.net.Address) !void {
        try self.local_candidates.append(self.allocator, .{
            .foundation = "1",
            .component = 1,
            .transport = "udp",
            .priority = candidate.calculatePriority(.host, 1),
            .address = addr,
            .candidate_type = .host,
        });
    }

    /// Get the STUN authentication key for this session
    /// For ICE-lite, the key is the local password when validating incoming requests
    /// The USERNAME in the request is "local_ufrag:remote_ufrag"
    fn getAuthKey(self: *const IceServer) []const u8 {
        return &self.local_pwd;
    }

    /// Process an incoming STUN message from a remote address
    /// Returns response bytes to send back, or null if no response needed
    pub fn processStunMessage(
        self: *IceServer,
        data: []const u8,
        remote_addr: std.net.Address,
        response_buf: []u8,
    ) !?usize {
        var msg = stun.parse(self.allocator, data) catch |e| {
            log.warn("failed to parse STUN message: {any}", .{e});
            return null;
        };
        defer msg.deinit();

        switch (msg.msg_type) {
            .binding_request => return try self.handleBindingRequest(&msg, remote_addr, response_buf),
            .binding_response => {
                // ICE-lite doesn't send requests, so we shouldn't get responses
                log.debug("ignoring unexpected binding response", .{});
                return null;
            },
            .binding_indication => {
                // Keepalive indication, no response needed
                return null;
            },
            else => {
                log.warn("unknown STUN message type: {d}", .{@intFromEnum(msg.msg_type)});
                return null;
            },
        }
    }

    fn handleBindingRequest(
        self: *IceServer,
        msg: *const stun.Message,
        remote_addr: std.net.Address,
        response_buf: []u8,
    ) !?usize {
        // Validate USERNAME attribute
        const username_attr = msg.getUsername() orelse {
            log.warn("STUN binding request missing USERNAME", .{});
            return try stun.buildBindingErrorResponse(
                response_buf,
                msg.transaction_id,
                400,
                "Missing USERNAME",
            );
        };

        // USERNAME format for ICE: "local_ufrag:remote_ufrag"
        // Validate that the local part matches our ufrag
        if (!self.validateUsername(username_attr)) {
            log.warn("STUN USERNAME mismatch", .{});
            return try stun.buildBindingErrorResponse(
                response_buf,
                msg.transaction_id,
                401,
                "Unauthorized",
            );
        }

        // Validate MESSAGE-INTEGRITY
        const key = self.getAuthKey();
        if (!msg.validateIntegrity(key)) {
            log.warn("STUN MESSAGE-INTEGRITY validation failed", .{});
            return try stun.buildBindingErrorResponse(
                response_buf,
                msg.transaction_id,
                401,
                "Unauthorized",
            );
        }

        // Build success response
        const response_len = try stun.buildBindingResponse(
            response_buf,
            msg.transaction_id,
            remote_addr,
            key,
        );

        // Update ICE state
        if (msg.hasUseCandidate()) {
            self.selected_remote = remote_addr;
            if (self.state == .new or self.state == .connected) {
                self.state = .completed;
                log.info("ICE completed, selected remote: {any}", .{remote_addr});
            }
        } else {
            if (self.state == .new) {
                self.state = .connected;
                log.info("ICE connected from: {any}", .{remote_addr});
            }
        }

        return response_len;
    }

    /// Validate that the USERNAME attribute matches "local_ufrag:remote_ufrag"
    fn validateUsername(self: *const IceServer, username: []const u8) bool {
        // Find the colon separator
        const colon_pos = std.mem.indexOf(u8, username, ":") orelse return false;

        const local_part = username[0..colon_pos];

        // The local part must match our local ufrag
        return std.mem.eql(u8, local_part, &self.local_ufrag);
    }

    /// Get local ICE ufrag as a string slice
    pub fn getLocalUfrag(self: *const IceServer) []const u8 {
        return &self.local_ufrag;
    }

    /// Get local ICE pwd as a string slice
    pub fn getLocalPwd(self: *const IceServer) []const u8 {
        return &self.local_pwd;
    }

    /// Check if ICE is in a state where media can flow
    pub fn isReady(self: *const IceServer) bool {
        return self.state == .connected or self.state == .completed;
    }
};

// --- Tests ---

test "ice_server_init" {
    var ice = IceServer.init(std.testing.allocator);
    defer ice.deinit();

    try std.testing.expectEqual(IceState.new, ice.state);
    try std.testing.expectEqual(@as(usize, 8), ice.getLocalUfrag().len);
    try std.testing.expectEqual(@as(usize, 24), ice.getLocalPwd().len);
    try std.testing.expect(!ice.isReady());
}

test "ice_server_set_remote_credentials" {
    var ice = IceServer.init(std.testing.allocator);
    defer ice.deinit();

    try ice.setRemoteCredentials("remote-ufrag", "remote-pwd-value");
    try std.testing.expectEqualStrings("remote-ufrag", ice.remote_ufrag.?);
    try std.testing.expectEqualStrings("remote-pwd-value", ice.remote_pwd.?);
}

test "ice_server_validate_username" {
    var ice = IceServer.init(std.testing.allocator);
    defer ice.deinit();

    // Build a valid username: "local_ufrag:remote_ufrag"
    var username_buf: [64]u8 = undefined;
    const username = std.fmt.bufPrint(&username_buf, "{s}:someremote", .{ice.getLocalUfrag()}) catch unreachable;
    try std.testing.expect(ice.validateUsername(username));

    // Invalid username
    try std.testing.expect(!ice.validateUsername("wrong:someremote"));
}

test "ice_server_process_binding_request" {
    const allocator = std.testing.allocator;
    var ice = IceServer.init(allocator);
    defer ice.deinit();

    // Build a STUN binding request with USERNAME and MESSAGE-INTEGRITY
    var req_buf: [512]u8 = undefined;
    var offset: usize = stun.HEADER_SIZE;

    // Header
    std.mem.writeInt(u16, req_buf[0..2], @intFromEnum(stun.MessageType.binding_request), .big);
    std.mem.writeInt(u32, req_buf[4..8], stun.MAGIC_COOKIE, .big);
    var txn_id: [12]u8 = undefined;
    for (0..12) |i| txn_id[i] = @intCast(i + 0x20);
    @memcpy(req_buf[8..20], &txn_id);

    // USERNAME: "local_ufrag:remote_ufrag"
    var username_buf: [64]u8 = undefined;
    const username = std.fmt.bufPrint(&username_buf, "{s}:remote123", .{ice.getLocalUfrag()}) catch unreachable;

    std.mem.writeInt(u16, req_buf[offset..][0..2], @intFromEnum(stun.AttributeType.username), .big);
    std.mem.writeInt(u16, req_buf[offset + 2 ..][0..2], @intCast(username.len), .big);
    @memcpy(req_buf[offset + 4 .. offset + 4 + username.len], username);
    const padded_username_len = (username.len + 3) & ~@as(usize, 3);
    // Zero padding
    for (username.len..padded_username_len) |i| {
        req_buf[offset + 4 + i] = 0;
    }
    offset += 4 + padded_username_len;

    // PRIORITY
    std.mem.writeInt(u16, req_buf[offset..][0..2], @intFromEnum(stun.AttributeType.priority), .big);
    std.mem.writeInt(u16, req_buf[offset + 2 ..][0..2], 4, .big);
    std.mem.writeInt(u32, req_buf[offset + 4 ..][0..4], 12345, .big);
    offset += 8;

    // USE-CANDIDATE
    std.mem.writeInt(u16, req_buf[offset..][0..2], @intFromEnum(stun.AttributeType.use_candidate), .big);
    std.mem.writeInt(u16, req_buf[offset + 2 ..][0..2], 0, .big);
    offset += 4;

    // MESSAGE-INTEGRITY: compute HMAC-SHA1 over the message so far
    // First set length to include MI
    const mi_adjusted_len: u16 = @intCast(offset - stun.HEADER_SIZE + 24);
    std.mem.writeInt(u16, req_buf[2..4], mi_adjusted_len, .big);

    var hmac = crypto.HmacSha1.init(ice.getLocalPwd());
    hmac.update(req_buf[0..offset]);
    var hmac_result: [20]u8 = undefined;
    hmac.final(&hmac_result);

    std.mem.writeInt(u16, req_buf[offset..][0..2], @intFromEnum(stun.AttributeType.message_integrity), .big);
    std.mem.writeInt(u16, req_buf[offset + 2 ..][0..2], 20, .big);
    @memcpy(req_buf[offset + 4 .. offset + 24], &hmac_result);
    offset += 24;

    // Final length
    std.mem.writeInt(u16, req_buf[2..4], @intCast(offset - stun.HEADER_SIZE), .big);

    // Process the request
    const remote_addr = try std.net.Address.parseIp4("10.0.0.1", 54321);
    var response_buf: [512]u8 = undefined;
    const response_len = try ice.processStunMessage(req_buf[0..offset], remote_addr, &response_buf);

    try std.testing.expect(response_len != null);
    try std.testing.expectEqual(IceState.completed, ice.state);
    try std.testing.expect(ice.selected_remote != null);
}
